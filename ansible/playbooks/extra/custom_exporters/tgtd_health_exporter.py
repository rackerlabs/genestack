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
    Counter,
    Gauge,
    generate_latest,
    write_to_textfile,
)

CMD_TIMEOUT = 5
JOURNAL_TIMEOUT = 15
DEFAULT_CINDER_VOLUMES_DIR = "/var/lib/cinder/volumes"

RE_TGT_TARGET = re.compile(r"^\s*Target\s+\d+:\s+(\S+)")
RE_IT_NEXUS = re.compile(r"^\s*I_T nexus:\s+\S+")
RE_BACKING_STORE_PATH = re.compile(r"^\s*Backing store path:\s*(.+)$")
RE_CONF_TARGET = re.compile(r"^\s*<target\s+([^>\s]+)\s*>")
RE_CONF_BACKING_STORE = re.compile(r"^\s*(?:backing-store|direct-store)\s+(\S+)")

ORPHAN_REASON_PRIORITY = {
    "missing_backing_store": 0,
    "no_backing_store_lun": 1,
    "stale_tgt_conf_missing_lv": 2,
}

TEARDOWN_ERROR_PATTERNS = (
    "still has it nexus",
    "bug still have sessions",
    "cannot find event",
)


def _configure_logger():
    """Configure local syslog (/dev/log) logging, plus stderr on TTY or fallback."""
    logger = logging.getLogger("tgtd_health_exporter")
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


def extract_volume_id(target_iqn, fallback):
    """Extract volume ID from an iSCSI target IQN with fallback."""
    if ":" in target_iqn:
        suffix = target_iqn.split(":")[-1]
        if suffix:
            return suffix
    return fallback


def parse_tgtadm_targets(output):
    """Parse `tgtadm --lld iscsi --op show --mode target` output.

    Returns a list of dicts with keys `target_iqn`, `backing_stores`, and
    `it_nexus_count`.
    """
    targets = []
    current_target = None

    for line in output.splitlines():
        match = RE_TGT_TARGET.match(line)
        if match:
            current_target = {
                "target_iqn": match.group(1),
                "backing_stores": [],
                "it_nexus_count": 0,
            }
            targets.append(current_target)
            continue

        if current_target is None:
            continue

        if RE_IT_NEXUS.match(line):
            current_target["it_nexus_count"] += 1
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
        except FileNotFoundError:
            # Benign race: Cinder removed the volume persistence file mid-scan.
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


def deduplicate_orphans(*orphan_iterables):
    """Deduplicate (target_iqn, volume_id, reason) tuples by target_iqn.

    Selects the highest-priority reason per target_iqn according to
    ORPHAN_REASON_PRIORITY and returns a sorted list of
    (target_iqn, volume_id, reason) tuples.
    """
    by_target = {}
    for iterable in orphan_iterables:
        for target_iqn, volume_id, reason in sorted(iterable):
            rank = ORPHAN_REASON_PRIORITY.get(reason, len(ORPHAN_REASON_PRIORITY))
            existing = by_target.get(target_iqn)
            if existing is None or rank < existing[0]:
                by_target[target_iqn] = (rank, volume_id, reason)

    return [
        (target_iqn, volume_id, reason)
        for target_iqn, (_, volume_id, reason) in sorted(by_target.items())
    ]


def parse_tgt_journal_teardown_errors(output):
    """Count journal lines containing tgtd teardown error indicators."""
    count = 0
    for line in output.splitlines():
        lowered = line.lower()
        if any(pattern in lowered for pattern in TEARDOWN_ERROR_PATTERNS):
            count += 1
    return count


def _run_stage(stage_name, func, *args, default=False):
    """Execute one isolated collection stage and log any unexpected exception."""
    try:
        return func(*args)
    except Exception:
        LOG.exception("Unhandled exception during %s collection", stage_name)
        return default


def _get_service_load_state():
    """Return tgt.service systemd LoadState string, or None on command failure."""
    rc, stdout, stderr = run_cmd(
        ["systemctl", "show", "tgt.service", "-p", "LoadState", "--value"],
        timeout=CMD_TIMEOUT,
    )
    load_state = stdout.strip()
    if rc != 0 or not load_state:
        LOG.error(
            "Failed to query tgt.service LoadState (rc=%d): %s",
            rc,
            stderr.strip() or stdout.strip() or "empty output",
        )
        return None
    return load_state


def _collect_service_active(registry):
    """Collect node_tgtd_service_active; return 1, 0, or None on failure."""
    rc, stdout, stderr = run_cmd(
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
        return active

    LOG.error(
        "Failed to check tgt.service active state (rc=%d, state=%r): %s",
        rc,
        state_text,
        stderr.strip() or "unexpected systemctl output",
    )
    return None


def _collect_targets_and_orphans(registry, active, cinder_volumes_dir):
    """Collect tgtd target, session, and orphan metrics; return True if clean."""
    if active is None:
        return False

    ok = True
    targets_count = 0
    sessions_count = 0
    tgtadm_orphans = set()

    if active == 1:
        tgt_rc, tgt_out, tgt_err = run_cmd(
            ["tgtadm", "--lld", "iscsi", "--op", "show", "--mode", "target"],
            timeout=CMD_TIMEOUT,
        )
        if tgt_rc != 0:
            LOG.error(
                "tgtadm target query failed (rc=%d): %s",
                tgt_rc,
                tgt_err.strip() or tgt_out.strip() or "command failed",
            )
            return False

        targets = parse_tgtadm_targets(tgt_out)
        targets_count = len(targets)
        sessions_count = sum(t["it_nexus_count"] for t in targets)
        tgtadm_orphans = find_tgtadm_orphans(targets)

    try:
        stale_conf_orphans = find_stale_cinder_volume_confs(cinder_volumes_dir)
    except OSError as exc:
        LOG.error(
            "Failed scanning Cinder volume configs in %s: %s",
            cinder_volumes_dir,
            exc,
        )
        stale_conf_orphans = set()
        ok = False

    orphans = deduplicate_orphans(tgtadm_orphans, stale_conf_orphans)

    Gauge(
        "node_tgtd_targets",
        "Number of exported iSCSI targets in tgtd",
        registry=registry,
    ).set(targets_count)
    Gauge(
        "node_tgtd_sessions",
        "Number of active iSCSI I_T nexus sessions across exported tgtd targets",
        registry=registry,
    ).set(sessions_count)
    orphan_target_info = Gauge(
        "node_tgtd_orphan_target_info",
        "1 for each detected orphaned tgtd target or stale Cinder tgt config",
        ["target_iqn", "volume_id", "reason"],
        registry=registry,
    )
    for target_iqn, volume_id, reason in orphans:
        orphan_target_info.labels(
            target_iqn=target_iqn,
            volume_id=volume_id,
            reason=reason,
        ).set(1)
    Gauge(
        "node_tgtd_orphan_targets",
        "Number of unique orphaned tgtd targets and stale tgt configs",
        registry=registry,
    ).set(len(orphans))
    return ok


def _collect_teardown_errors(registry):
    """Collect node_tgtd_teardown_errors_15m from journald; return True if clean."""
    rc, stdout, stderr = run_cmd(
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
    if rc != 0:
        LOG.error(
            "journalctl query for tgt.service failed (rc=%d): %s",
            rc,
            stderr.strip() or stdout.strip() or "command failed",
        )
        return False

    teardown_errors = parse_tgt_journal_teardown_errors(stdout)
    Gauge(
        "node_tgtd_teardown_errors_15m",
        "Count of tgt.service journal teardown error lines in the last 15m",
        registry=registry,
    ).set(teardown_errors)
    return True


def _collect_restarts(registry):
    """Collect node_tgtd_restarts from systemd NRestarts; return True if clean."""
    rc, stdout, stderr = run_cmd(
        ["systemctl", "show", "tgt.service", "-p", "NRestarts", "--value"],
        timeout=CMD_TIMEOUT,
    )
    raw_restarts = stdout.strip()
    if rc != 0:
        LOG.error(
            "Failed to query tgt.service NRestarts (rc=%d): %s",
            rc,
            stderr.strip() or raw_restarts or "command failed",
        )
        return False

    try:
        restarts = int(raw_restarts)
    except ValueError:
        LOG.error(
            "Unexpected non-integer NRestarts value for tgt.service: %r",
            raw_restarts,
        )
        return False

    if restarts < 0:
        LOG.error("Unexpected negative NRestarts value for tgt.service: %d", restarts)
        return False

    restarts_counter = Counter(
        "node_tgtd_restarts",
        "Total number of systemd restarts recorded for tgt.service",
        registry=registry,
    )
    if restarts > 0:
        restarts_counter.inc(restarts)
    return True


def collect(cinder_volumes_dir=DEFAULT_CINDER_VOLUMES_DIR):
    """Collect tgtd health metrics into a fresh CollectorRegistry."""
    registry = CollectorRegistry()

    scrape_success_gauge = Gauge(
        "node_tgtd_exporter_scrape_success",
        "1 if the tgtd health exporter scrape succeeded cleanly, else 0",
        registry=registry,
    )

    load_state = _run_stage("load_state", _get_service_load_state, default=None)
    if load_state is None:
        scrape_success_gauge.set(0)
        return registry
    if load_state == "not-found":
        scrape_success_gauge.set(1)
        return registry

    active = _run_stage(
        "service_active", _collect_service_active, registry, default=None
    )
    targets_ok = _run_stage(
        "targets_and_orphans",
        _collect_targets_and_orphans,
        registry,
        active,
        cinder_volumes_dir,
    )
    journal_ok = _run_stage(
        "journal_teardown_errors", _collect_teardown_errors, registry
    )
    restarts_ok = _run_stage("service_restarts", _collect_restarts, registry)

    scrape_success = int(
        active is not None and targets_ok and journal_ok and restarts_ok
    )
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
