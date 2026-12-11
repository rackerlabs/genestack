#!/usr/bin/env python3
# Copyright 2026-Present, Rackspace Technology, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""
iSCSI session health metrics textfile collector for Prometheus node_exporter.
"""

import argparse
import os
import re
import subprocess
import sys

# Disable automatic addition of _created series. Must be set
# before importing prometheus_client.
os.environ["PROMETHEUS_DISABLE_CREATED_SERIES"] = "true"

from prometheus_client import (  # noqa: E402
    CollectorRegistry,
    Gauge,
    generate_latest,
    write_to_textfile,
)

CMD_TIMEOUT = 5
JOURNAL_TIMEOUT = 15

# open-iscsi reports "LOGGED_IN" for session state (from sysfs) and
# "LOGGED IN" (space) for connection state; accept both as healthy.
HEALTHY_STATES = frozenset({"LOGGED_IN", "LOGGED IN"})

RE_TARGET = re.compile(r"^\s*Target:\s+(\S+)")
RE_CURRENT_PORTAL = re.compile(r"^\s*Current Portal:\s+(.+)$")
RE_SID = re.compile(r"^\s*SID:\s+(\S+)")
RE_CONN_STATE = re.compile(r"^\s*iSCSI Connection State:\s*(.+)$")
RE_SESSION_STATE = re.compile(r"^\s*iSCSI Session State:\s*(.+)$")


def run_cmd(cmd, timeout=CMD_TIMEOUT):
    """Execute an external command with a timeout guard.

    Returns a tuple of (returncode, stdout, stderr).
    """
    env = dict(os.environ, LC_ALL="C")
    try:
        proc = subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
            env=env,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except subprocess.TimeoutExpired:
        return 124, "", f"command timed out after {timeout}s"
    except FileNotFoundError:
        return 127, "", f"command not found: {cmd[0]}"
    except OSError as exc:
        return 1, "", str(exc)


def parse_portal_ip(portal):
    """Extract IPv4 or IPv6 address from an iscsiadm portal string.

    Examples:
        "192.0.2.10:3260,1" -> "192.0.2.10"
        "[fd00::1]:3260,1"  -> "fd00::1"
        "fd00::1:3260,1"    -> "fd00::1"
    """
    stripped = portal.strip()
    if not stripped:
        return ""
    first_token = stripped.split()[0]
    has_tpgt = "," in first_token
    token = first_token.split(",", 1)[0]
    if token.startswith("["):
        end_bracket = token.find("]")
        if end_bracket != -1:
            return token[1:end_bracket]
        return token.lstrip("[")
    if has_tpgt and ":" in token:
        return token.rsplit(":", 1)[0]
    if token.count(":") == 1:
        return token.split(":", 1)[0]
    return token


def parse_iscsiadm_sessions(output):
    """Parse `iscsiadm -m session -P 3` output into a list of session dicts."""
    sessions = []
    current_target = None
    current_portal = ""
    current_sid = None
    current_conn_state = "UNKNOWN"
    current_session_state = "UNKNOWN"

    def flush():
        nonlocal current_sid, current_conn_state, current_session_state
        if current_sid is not None:
            sessions.append(
                {
                    "target_iqn": current_target or "unknown",
                    "portal_ip": current_portal or "unknown",
                    "sid": current_sid,
                    "session_state": current_session_state,
                    "conn_state": current_conn_state,
                }
            )
            current_sid = None
            current_conn_state = "UNKNOWN"
            current_session_state = "UNKNOWN"

    for line in output.splitlines():
        match = RE_TARGET.match(line)
        if match:
            flush()
            current_target = match.group(1)
            current_portal = ""
            continue

        match = RE_CURRENT_PORTAL.match(line)
        if match:
            flush()
            current_portal = parse_portal_ip(match.group(1))
            continue

        match = RE_SID.match(line)
        if match:
            flush()
            current_sid = match.group(1)
            current_conn_state = "UNKNOWN"
            current_session_state = "UNKNOWN"
            continue

        match = RE_CONN_STATE.match(line)
        if match:
            current_conn_state = match.group(1).strip()
            continue

        match = RE_SESSION_STATE.match(line)
        if match:
            current_session_state = match.group(1).strip()
            continue

    flush()
    return sessions


def is_session_unhealthy(session):
    """Return True if either session_state or conn_state is not logged in."""
    return (
        session["session_state"] not in HEALTHY_STATES
        or session["conn_state"] not in HEALTHY_STATES
    )


def parse_iscsid_journal(output):
    """Count orphan login rejections and 1020/1022 connection errors in journal."""
    orphan_rejected = 0
    err_1020 = 0
    err_1022 = 0

    for line in output.splitlines():
        lowered = line.lower()
        if "target not found" in lowered:
            orphan_rejected += 1
        if "error (1020" in lowered:
            err_1020 += 1
        if "error (1022" in lowered:
            err_1022 += 1

    return orphan_rejected, err_1020, err_1022


def collect():
    """Collect iSCSI session and iscsid metrics into a fresh CollectorRegistry."""
    registry = CollectorRegistry()

    scrape_success_gauge = Gauge(
        "node_iscsi_exporter_scrape_success",
        "1 if the iSCSI session exporter scrape succeeded cleanly, else 0",
        registry=registry,
    )

    scrape_success = 1

    try:
        ls_rc, ls_out, _ = run_cmd(
            ["systemctl", "show", "iscsid.service", "-p", "LoadState", "--value"],
            timeout=CMD_TIMEOUT,
        )
        load_state = ls_out.strip()
        if ls_rc != 0 or not load_state:
            scrape_success_gauge.set(0)
            return registry
        if load_state == "not-found":
            scrape_success_gauge.set(1)
            return registry

        active = None
        rc, stdout, _ = run_cmd(
            ["systemctl", "is-active", "iscsid.service"], timeout=CMD_TIMEOUT
        )
        state_text = stdout.strip()
        if rc in (0, 3) and state_text:
            active = 1 if (rc == 0 and state_text == "active") else 0
            Gauge(
                "node_iscsid_service_active",
                "1 if iscsid.service is active, else 0",
                registry=registry,
            ).set(active)
        else:
            scrape_success = 0

        session_unhealthy = Gauge(
            "node_iscsi_session_unhealthy",
            "1 for each iSCSI session not in LOGGED_IN state",
            ["target_iqn", "portal_ip", "sid", "session_state", "conn_state"],
            registry=registry,
        )
        unhealthy_sessions_gauge = Gauge(
            "node_iscsi_unhealthy_sessions",
            "Number of unhealthy iSCSI sessions",
            registry=registry,
        )
        sessions_gauge = Gauge(
            "node_iscsi_sessions",
            "Number of parsed iSCSI sessions",
            registry=registry,
        )
        orphan_login_rejected_5m = Gauge(
            "node_iscsi_orphan_login_rejected_5m",
            "Count of iscsid journal lines with 'target not found' in the last 6m",
            registry=registry,
        )
        conn_errors_5m = Gauge(
            "node_iscsi_conn_errors_5m",
            "Count of iscsid journal connection errors in the last 6m by error code",
            ["error_code"],
            registry=registry,
        )

        sessions = []
        unhealthy_count = 0
        if active == 1:
            iscsi_rc, iscsi_out, _ = run_cmd(
                ["iscsiadm", "-m", "session", "-P", "3"], timeout=CMD_TIMEOUT
            )
            if iscsi_rc == 0:
                sessions = parse_iscsiadm_sessions(iscsi_out)
            elif iscsi_rc == 21:
                # open-iscsi exit code 21: No active sessions
                sessions = []
            else:
                sessions = []
                scrape_success = 0

        for sess in sessions:
            if is_session_unhealthy(sess):
                session_unhealthy.labels(
                    target_iqn=sess["target_iqn"],
                    portal_ip=sess["portal_ip"],
                    sid=sess["sid"],
                    session_state=sess["session_state"],
                    conn_state=sess["conn_state"],
                ).set(1)
                unhealthy_count += 1

        sessions_gauge.set(len(sessions))
        unhealthy_sessions_gauge.set(unhealthy_count)

        orphan_rejected = 0
        err_1020 = 0
        err_1022 = 0
        journal_rc, journal_out, _ = run_cmd(
            [
                "journalctl",
                "-u",
                "iscsid.service",
                "--since",
                "6 minutes ago",
                "--no-pager",
                "-q",
            ],
            timeout=JOURNAL_TIMEOUT,
        )
        if journal_rc == 0:
            orphan_rejected, err_1020, err_1022 = parse_iscsid_journal(journal_out)
        else:
            scrape_success = 0

        orphan_login_rejected_5m.set(orphan_rejected)
        conn_errors_5m.labels(error_code="1020").set(err_1020)
        conn_errors_5m.labels(error_code="1022").set(err_1022)
    except Exception:
        scrape_success = 0

    scrape_success_gauge.set(scrape_success)
    return registry


def parse_args(argv=None):
    """Parse CLI arguments."""
    parser = argparse.ArgumentParser(
        description="iSCSI session health Prometheus textfile exporter"
    )
    parser.add_argument(
        "--output",
        default=None,
        help="Optional output file path for atomic textfile write",
    )
    return parser.parse_args(argv)


def main(argv=None):
    """CLI entry point."""
    args = parse_args(argv)
    registry = collect()
    if args.output:
        write_to_textfile(args.output, registry)
    else:
        sys.stdout.write(generate_latest(registry).decode("utf-8"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
