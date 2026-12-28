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
import logging
import logging.handlers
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
INVALID_PORTAL_IPS = frozenset({"0.0.0.0", "::", "unknown"})

RE_TARGET = re.compile(r"^\s*Target:\s+(\S+)")
RE_CURRENT_PORTAL = re.compile(r"^\s*Current Portal:\s*(.*)$")
RE_PERSISTENT_PORTAL = re.compile(r"^\s*Persistent Portal:\s+(.+)$")
RE_SID = re.compile(r"^\s*SID:\s+(\S+)")
RE_CONN_STATE = re.compile(r"^\s*iSCSI Connection State:\s*(.+)$")
RE_SESSION_STATE = re.compile(r"^\s*iSCSI Session State:\s*(.+)$")


def _configure_logger():
    """Configure local syslog (/dev/log) logging, plus stderr on TTY or fallback."""
    logger = logging.getLogger("iscsi_session_exporter")
    if logger.handlers:
        return logger
    logger.setLevel(logging.WARNING)
    logger.propagate = False

    syslog_attached = False
    if os.path.exists("/dev/log"):
        try:
            syslog_handler = logging.handlers.SysLogHandler(address="/dev/log")
            syslog_handler.setFormatter(
                logging.Formatter("%(name)s[%(process)d]: %(levelname)s: %(message)s")
            )
            logger.addHandler(syslog_handler)
            syslog_attached = True
        except OSError:
            pass

    if sys.stderr.isatty() or not syslog_attached:
        stderr_handler = logging.StreamHandler(sys.stderr)
        stderr_handler.setFormatter(
            logging.Formatter("%(name)s: %(levelname)s: %(message)s")
        )
        logger.addHandler(stderr_handler)

    return logger


LOG = _configure_logger()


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
    """Parse `iscsiadm -m session -P 1` into `{target_iqn: [session_dict, ...]}`."""
    targets = {}
    target_sessions = None
    portal = {}
    session = None

    for line in output.splitlines():
        if match := RE_TARGET.match(line):
            target_sessions = targets.setdefault(match.group(1), [])
            portal = {}
            session = None
        elif match := RE_CURRENT_PORTAL.match(line):
            portal = {
                "current_portal": parse_portal_ip(match.group(1)),
                "persistent_portal": "",
            }
            session = None
        elif match := RE_PERSISTENT_PORTAL.match(line):
            portal["persistent_portal"] = parse_portal_ip(match.group(1))
        elif match := RE_SID.match(line):
            if target_sessions is None:
                target_sessions = targets.setdefault("unknown", [])
            session = {
                "current_portal": portal.get("current_portal", ""),
                "persistent_portal": portal.get("persistent_portal", ""),
                "sid": match.group(1),
                "session_state": "UNKNOWN",
                "conn_state": "UNKNOWN",
            }
            target_sessions.append(session)
        elif session is not None and (match := RE_CONN_STATE.match(line)):
            session["conn_state"] = match.group(1).strip()
        elif session is not None and (match := RE_SESSION_STATE.match(line)):
            session["session_state"] = match.group(1).strip()

    return targets


def is_session_unhealthy(session):
    """Return True if either session_state or conn_state is not logged in."""
    return (
        session["session_state"] not in HEALTHY_STATES
        or session["conn_state"] not in HEALTHY_STATES
    )


def resolve_portal_ip(session):
    """Prefer current_portal; fall back to persistent_portal when socket is down."""
    for key in ("current_portal", "persistent_portal"):
        ip = session.get(key, "")
        if ip and ip not in INVALID_PORTAL_IPS:
            return ip
    return "unknown"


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


def _run_stage(stage_name, func, *args, default=False):
    """Execute one isolated collection stage and log any unexpected exception."""
    try:
        return func(*args)
    except Exception:
        LOG.exception("Unhandled exception during %s collection", stage_name)
        return default


def _get_service_load_state():
    """Return iscsid.service systemd LoadState string, or None on command failure."""
    rc, stdout, stderr = run_cmd(
        ["systemctl", "show", "iscsid.service", "-p", "LoadState", "--value"],
        timeout=CMD_TIMEOUT,
    )
    load_state = stdout.strip()
    if rc != 0 or not load_state:
        LOG.error(
            "Failed to query iscsid.service LoadState (rc=%d): %s",
            rc,
            stderr.strip() or stdout.strip() or "empty output",
        )
        return None
    return load_state


def _collect_service_active(registry):
    """Collect node_iscsid_service_active; return True if clean."""
    rc, stdout, stderr = run_cmd(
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
        return True

    LOG.error(
        "Failed to check iscsid.service active state (rc=%d, state=%r): %s",
        rc,
        state_text,
        stderr.strip() or "unexpected systemctl output",
    )
    return False


def _collect_sessions(registry):
    """Collect kernel Open-iSCSI session gauges via iscsiadm; return True if clean."""
    # Active Open-iSCSI sessions live in kernel /sys/class/iscsi_session
    # even if userspace iscsid.service is inactive or socket-idle.
    iscsi_rc, iscsi_out, iscsi_err = run_cmd(
        ["iscsiadm", "-m", "session", "-P", "1"], timeout=CMD_TIMEOUT
    )
    if iscsi_rc not in (0, 21):
        LOG.error(
            "iscsiadm session query failed (rc=%d): %s",
            iscsi_rc,
            iscsi_err.strip() or iscsi_out.strip() or "command failed",
        )
        return False

    # open-iscsi exit code 21: No active sessions
    targets = parse_iscsiadm_sessions(iscsi_out) if iscsi_rc == 0 else {}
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
    total_sessions = 0
    unhealthy_count = 0
    for target_iqn, target_sessions in targets.items():
        total_sessions += len(target_sessions)
        for sess in target_sessions:
            if is_session_unhealthy(sess):
                session_unhealthy.labels(
                    target_iqn=target_iqn,
                    portal_ip=resolve_portal_ip(sess),
                    sid=sess["sid"],
                    session_state=sess["session_state"],
                    conn_state=sess["conn_state"],
                ).set(1)
                unhealthy_count += 1

    sessions_gauge.set(total_sessions)
    unhealthy_sessions_gauge.set(unhealthy_count)
    return True


def _collect_journal_errors(registry):
    """Collect iscsid journal rejection and 1020/1022 error counts; return True if clean."""
    journal_rc, journal_out, journal_err = run_cmd(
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
    if journal_rc != 0:
        LOG.error(
            "journalctl query for iscsid.service failed (rc=%d): %s",
            journal_rc,
            journal_err.strip() or journal_out.strip() or "command failed",
        )
        return False

    orphan_rejected, err_1020, err_1022 = parse_iscsid_journal(journal_out)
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
    orphan_login_rejected_5m.set(orphan_rejected)
    conn_errors_5m.labels(error_code="1020").set(err_1020)
    conn_errors_5m.labels(error_code="1022").set(err_1022)
    return True


def collect():
    """Collect iSCSI session and iscsid metrics into a fresh CollectorRegistry."""
    registry = CollectorRegistry()

    scrape_success_gauge = Gauge(
        "node_iscsi_exporter_scrape_success",
        "1 if the iSCSI session exporter scrape succeeded cleanly, else 0",
        registry=registry,
    )

    load_state = _run_stage("load_state", _get_service_load_state, default=None)
    if load_state is None:
        scrape_success_gauge.set(0)
        return registry
    if load_state == "not-found":
        scrape_success_gauge.set(1)
        return registry

    active_ok = _run_stage("service_active", _collect_service_active, registry)
    sessions_ok = _run_stage("iscsi_sessions", _collect_sessions, registry)
    journal_ok = _run_stage("journal_errors", _collect_journal_errors, registry)

    scrape_success = int(active_ok and sessions_ok and journal_ok)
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
        try:
            write_to_textfile(args.output, registry)
        except OSError as exc:
            LOG.error("Failed writing metrics textfile %s: %s", args.output, exc)
            return 1
    else:
        sys.stdout.write(generate_latest(registry).decode("utf-8"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
