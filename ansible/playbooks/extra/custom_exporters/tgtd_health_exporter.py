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
tgtd iSCSI target health metrics textfile collector for Prometheus node_exporter.
"""

import argparse
import glob
import os
import re
import subprocess
import sys

# Disable automatic addition of _created series. Must be set
# before importing prometheus_client.
os.environ["PROMETHEUS_DISABLE_CREATED_SERIES"] = "true"

from prometheus_client import (  # noqa: E402
    CollectorRegistry,
    Counter,
    Gauge,
    generate_latest,
    write_to_textfile,
)

CMD_TIMEOUT = 5
JOURNAL_TIMEOUT = 15
DEFAULT_CINDER_VOLUMES_DIR = "/var/lib/cinder/volumes"

RE_TGT_TARGET = re.compile(r"^\s*Target\s+\d+:\s+(\S+)")
RE_BACKING_STORE_PATH = re.compile(r"^\s*Backing store path:\s*(.+)$")
RE_CONF_TARGET = re.compile(r"^\s*<target\s+([^>\s]+)\s*>")
RE_CONF_BACKING_STORE = re.compile(r"^\s*(?:backing-store|direct-store)\s+(\S+)")

TEARDOWN_ERROR_PATTERNS = (
    "still has it nexus",
    "bug still have sessions",
    "cannot find event",
)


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


def extract_volume_id(target_iqn, fallback):
    """Extract volume ID from an iSCSI target IQN with fallback."""
    if ":" in target_iqn:
        suffix = target_iqn.split(":")[-1]
        if suffix:
            return suffix
    return fallback


def parse_tgtadm_targets(output):
    """Parse `tgtadm --lld iscsi --op show --mode target` output.

    Returns a list of dicts with keys `target_iqn` and `backing_stores`.
    """
    targets = []
    current_target = None

    for line in output.splitlines():
        match = RE_TGT_TARGET.match(line)
        if match:
            current_target = {
                "target_iqn": match.group(1),
                "backing_stores": [],
            }
            targets.append(current_target)
            continue

        if current_target is None:
            continue

        match = RE_BACKING_STORE_PATH.match(line)
        if match:
            bp = match.group(1).strip()
            if bp and bp.lower() != "none":
                current_target["backing_stores"].append(bp)

    return targets


def find_tgtadm_orphans(targets):
    """Detect orphaned tgtd targets from parsed tgtadm output.

    Returns a set of (target_iqn, volume_id, reason) tuples.
    """
    orphans = set()
    for target in targets:
        iqn = target["target_iqn"]
        volume_id = extract_volume_id(iqn, iqn)
        backing_stores = target["backing_stores"]
        if not backing_stores:
            orphans.add((iqn, volume_id, "no_backing_store_lun"))
        else:
            for bp in backing_stores:
                if not os.path.exists(bp):
                    orphans.add((iqn, volume_id, "missing_backing_store"))
    return orphans


def find_stale_cinder_volume_confs(cinder_volumes_dir=DEFAULT_CINDER_VOLUMES_DIR):
    """Scan Cinder tgt persistence files for backing stores missing on disk.

    Returns a set of (target_iqn, volume_id, reason) tuples.
    """
    orphans = set()
    if not cinder_volumes_dir or not os.path.isdir(cinder_volumes_dir):
        return orphans

    # Matches `/etc/tgt/conf.d/cinder.conf`: `include /var/lib/cinder/volumes/*`
    # Supports both bare UUID filenames (e.g. cinder-rxt) and `volume-<uuid>`.
    pattern = os.path.join(cinder_volumes_dir, "*")
    for filepath in sorted(glob.glob(pattern)):
        filename = os.path.basename(filepath)
        if filename.startswith(".") or not os.path.isfile(filepath):
            continue
        try:
            with open(filepath, "r", encoding="utf-8", errors="replace") as fh:
                content = fh.read()
        except OSError:
            continue

        target_iqn = filename
        backing_paths = []
        for line in content.splitlines():
            target_match = RE_CONF_TARGET.match(line)
            if target_match:
                target_iqn = target_match.group(1)
                continue
            bs_match = RE_CONF_BACKING_STORE.match(line)
            if bs_match:
                backing_paths.append(bs_match.group(1))

        volume_id = extract_volume_id(target_iqn, filename)
        for bp in backing_paths:
            if not os.path.exists(bp):
                orphans.add((target_iqn, volume_id, "stale_tgt_conf_missing_lv"))

    return orphans


def parse_tgt_journal_teardown_errors(output):
    """Count journal lines containing tgtd teardown error indicators."""
    count = 0
    for line in output.splitlines():
        lowered = line.lower()
        if any(pattern in lowered for pattern in TEARDOWN_ERROR_PATTERNS):
            count += 1
    return count


def collect(cinder_volumes_dir=DEFAULT_CINDER_VOLUMES_DIR):
    """Collect tgtd health metrics into a fresh CollectorRegistry."""
    registry = CollectorRegistry()

    scrape_success_gauge = Gauge(
        "node_tgtd_exporter_scrape_success",
        "1 if the tgtd health exporter scrape succeeded cleanly, else 0",
        registry=registry,
    )

    scrape_success = 1

    try:
        ls_rc, ls_out, _ = run_cmd(
            ["systemctl", "show", "tgt.service", "-p", "LoadState", "--value"],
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
            ["systemctl", "is-active", "tgt.service"], timeout=CMD_TIMEOUT
        )
        state_text = stdout.strip()
        if rc in (0, 3) and state_text:
            active = 1 if (rc == 0 and state_text == "active") else 0
            Gauge(
                "node_tgtd_service_active",
                "1 if tgt.service is active, else 0",
                registry=registry,
            ).set(active)
        else:
            scrape_success = 0

        targets_gauge = Gauge(
            "node_tgtd_targets",
            "Number of exported iSCSI targets in tgtd",
            registry=registry,
        )
        orphan_target_info = Gauge(
            "node_tgtd_orphan_target_info",
            "1 for each detected orphaned tgtd target or stale Cinder tgt config",
            ["target_iqn", "volume_id", "reason"],
            registry=registry,
        )
        orphan_targets_gauge = Gauge(
            "node_tgtd_orphan_targets",
            "Number of unique orphaned tgtd targets and stale tgt configs",
            registry=registry,
        )
        teardown_errors_gauge = Gauge(
            "node_tgtd_teardown_errors_15m",
            "Count of tgt.service journal teardown error lines in the last 15m",
            registry=registry,
        )

        targets_count = 0
        orphans = set()
        if active == 1:
            tgt_rc, tgt_out, _ = run_cmd(
                ["tgtadm", "--lld", "iscsi", "--op", "show", "--mode", "target"],
                timeout=CMD_TIMEOUT,
            )
            if tgt_rc == 0:
                targets = parse_tgtadm_targets(tgt_out)
                targets_count = len(targets)
                orphans.update(find_tgtadm_orphans(targets))
            else:
                scrape_success = 0

        orphans.update(find_stale_cinder_volume_confs(cinder_volumes_dir))

        targets_gauge.set(targets_count)
        for target_iqn, volume_id, reason in sorted(orphans):
            orphan_target_info.labels(
                target_iqn=target_iqn,
                volume_id=volume_id,
                reason=reason,
            ).set(1)
        orphan_targets_gauge.set(len(orphans))

        teardown_errors = 0
        journal_rc, journal_out, _ = run_cmd(
            [
                "journalctl",
                "-u",
                "tgt.service",
                "--since",
                "15 minutes ago",
                "--no-pager",
                "-q",
            ],
            timeout=JOURNAL_TIMEOUT,
        )
        if journal_rc == 0:
            teardown_errors = parse_tgt_journal_teardown_errors(journal_out)
        else:
            scrape_success = 0
        teardown_errors_gauge.set(teardown_errors)

        restarts_rc, restarts_out, _ = run_cmd(
            ["systemctl", "show", "tgt.service", "-p", "NRestarts", "--value"],
            timeout=CMD_TIMEOUT,
        )
        raw_restarts = restarts_out.strip()
        if restarts_rc == 0 and raw_restarts.isdigit():
            restarts = int(raw_restarts)
            restarts_counter = Counter(
                "node_tgtd_restarts",
                "Total number of systemd restarts recorded for tgt.service",
                registry=registry,
            )
            if restarts > 0:
                restarts_counter.inc(restarts)
        else:
            scrape_success = 0
    except Exception:
        scrape_success = 0

    scrape_success_gauge.set(scrape_success)
    return registry


def parse_args(argv=None):
    """Parse CLI arguments."""
    parser = argparse.ArgumentParser(
        description="tgtd health Prometheus textfile exporter"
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
