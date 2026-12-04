#!/bin/bash

# The Swift client image runs as GID 42424. Files created by the root-running
# snapshot container must remain writable through the Pod's fsGroup.
umask 0002
PAIRS_DIR="$BACKUP_DIR/pairs"
SNAPSHOT_STATUS_DIR="/snapshot-status"

log_level() {
    local LEVEL="$1"
    case "$LEVEL" in
      DEBUG)
        echo 5
        ;;
      INFO)
        echo 4
        ;;
      WARNING)
        echo 3
        ;;
      ERROR)
        echo 2
        ;;
      CRITICAL)
        echo 1
        ;;
      *)
        exit 3
        ;;
    esac
}

log_line() {
    local LEVEL
    LEVEL="$(log_level "$1")"
    if [[ "$LEVEL" -le "$(log_level "$LOG_LEVEL")" ]]
    then
        local line
        line=$(date +"%b %d %H:%M:%S $*")
        echo "$line" | tee -a "$LOG_FILE"
    fi
}

declare -A metric_types=(
    ["run_count"]="counter"
    ["run_timestamp"]="counter"
    ["save_pairs_to_disk_success_count"]="counter"
    ["save_pairs_to_disk_success_timestamp"]="counter"
    ["save_pairs_to_disk_failure_count"]="counter"
    ["save_pairs_to_disk_failure_timestamp"]="counter"
    ["upload_attempt_count"]="counter"
    ["upload_attempt_timestamp"]="counter"
    ["upload_pairs_success_count"]="counter"
    ["upload_pairs_success_timestamp"]="counter"
    ["upload_pairs_failure_count"]="counter"
    ["upload_pairs_failure_timestamp"]="counter"
    ["disk_files_gauge"]="gauge"
    ["disk_used_percent_gauge"]="gauge"
    ["swift_objects_gauge"]="gauge"
)

init_metrics() {
    STATS_DIR="${BACKUP_DIR}/stats"
    [[ -d "$STATS_DIR" ]] || mkdir "$STATS_DIR"

    # Initialize metrics/stats files with 0 if they don't exist.
    for metric_filename in "${!metric_types[@]}"
    do
        metric_file_fullname="${STATS_DIR}/$metric_filename"
        [[ -e "$metric_file_fullname" ]] || echo "0" > "$metric_file_fullname"
    done
}

# get_metric takes the metric name, reads the metric file, and echos the value
get_metric() {
    local STAT_NAME
    local STAT_FULL_FILENAME
    STAT_NAME="$1"
    STAT_FULL_FILENAME="${STATS_DIR}/$STAT_NAME"
    VALUE="$(cat "$STAT_FULL_FILENAME")"
    echo "$VALUE"
}

# update count $1: stat name, $2 new value
# Used for updating disk file count and Cloud Files object counts.
update_metric() {
    local STAT_NAME
    local VALUE
    STAT_NAME="$1"
    VALUE="$2"
    STAT_FULL_FILENAME="${STATS_DIR}/$STAT_NAME"
    echo "$VALUE" > "$STAT_FULL_FILENAME"
}

# increment increments a stats counter $1 by 1
increment() {
    local VALUE
    local METRIC_NAME
    METRIC_NAME="$1"
    VALUE="$(get_metric "$METRIC_NAME")"
    ((VALUE++))
    update_metric "$METRIC_NAME" "$VALUE"
}

# Save epoch time to metric $1
timestamp_metric() {
    local METRIC_NAME
    METRIC_NAME="$1"
    update_metric "$METRIC_NAME" "$(date +%s)"
}

finalize_and_upload_metrics() {
    local FILE_COUNT
    FILE_COUNT=$(find "$BACKUP_DIR" -type f \
        \( -name "*.backup" -o -name "*.backup.gz" \) | wc -l)
    update_metric disk_files_gauge "$FILE_COUNT"
    local DISK_PERCENT_USED
    DISK_PERCENT_USED=$(df "$BACKUP_DIR" | perl -lane 'next unless $. == 2; print int($F[4])')
    update_metric disk_used_percent_gauge "$DISK_PERCENT_USED"
    local OBJECT_COUNT
    if [[ "${PHASE:-}" == "upload" ]]
    then
        OBJECT_COUNT=$($SWIFT stat "$CONTAINER" | awk '/Objects:/ { print $2 }')
        update_metric swift_objects_gauge "$OBJECT_COUNT"
    fi

    if [[ "$PROMETHEUS_UPLOAD" != "true" ]]
    then
        return 0
    fi

    for metric in "${!metric_types[@]}"
    do
        if ! echo "# TYPE $metric ${metric_types[$metric]}
$metric{label=\"ovn-backup\"} $(get_metric "$metric")" | \
            curl --silent --show-error --fail --max-time 10 \
                "$PROMETHEUS_PUSHGATEWAY_URL/metrics/job/$PROMETHEUS_JOB_NAME" \
                --data-binary @-
        then
            log_line WARNING "Failed to push metric $metric to Pushgateway" >&2
        fi
    done

    # Put metrics in the log if running at DEBUG level.
    perl -ne 'print "$ARGV $_"' /backup/stats/* | cut -d / -f 4 | \
    while read -r read_metric
    do
        log_line DEBUG "run end metric $read_metric"
    done

    return 0
}

cleanup_backups() {
    # Keep the previous retention policy for legacy, unpaired backups.
    find "$BACKUP_DIR" -path "$PAIRS_DIR" -prune -o -type f \
        \( -name "*.backup" -o -name "*.backup.gz" \) \
        -ctime +"$RETENTION_DAYS" -exec rm -f -- {} + || return 1

    local pair age_path expired retired
    for pair in "$PAIRS_DIR"/.expired-*
    do
        [[ -d "$pair" ]] || continue
        find "$pair" -depth -delete || return 1
    done
    for pair in "$PAIRS_DIR"/pair-* "$PAIRS_DIR"/.stage-*
    do
        [[ -d "$pair" ]] || continue
        age_path="$pair"
        if [[ "${pair##*/}" == pair-* ]]
        then
            age_path="$pair/.uploaded"
            if [[ "$SWIFT_TEMPAUTH_UPLOAD" != "true" && ! -f "$age_path" ]]
            then
                age_path="$pair/.local-only"
            fi
            [[ -f "$age_path" ]] || continue
        fi
        expired=$(find "$age_path" -maxdepth 0 -mtime +"$RETENTION_DAYS" -print) || return 1
        if [[ -n "$expired" ]]
        then
            # Remove the directory from the queue before deleting its files.
            retired="$PAIRS_DIR/.expired-${pair##*/}"
            mv -- "$pair" "$retired" && find "$retired" -depth -delete || return 1
        fi
    done
}

save_database() (
    local database="$1"
    local output_dir="$2"
    mkdir "$output_dir" && cd "$output_dir" || return 1
    if ! /kube-ovn/kubectl-ko "$database" backup
    then
        log_line ERROR "$database backup failed"
        return 1
    fi
    local files=( ./*.backup )
    if [[ ${#files[@]} -ne 1 || ! -f "${files[0]}" || ! -s "${files[0]}" ]]
    then
        log_line ERROR "Expected one nonempty $database backup"
        return 1
    fi
    mv -- "${files[0]}" "../$database.backup" || return 1
    cd .. && rmdir "$output_dir" || return 1
    if ! gzip "$database.backup" || ! chmod g+r "$database.backup.gz"
    then
        log_line ERROR "Unable to prepare compressed $database backup"
        return 1
    fi
)

save_pair() {
    local stage pair_id
    stage=$(mktemp -d "$PAIRS_DIR/.stage-$(date -u +%Y%m%dT%H%M%SZ).XXXXXXXX") || return 1
    pair_id="pair-${stage##*/.stage-}"

    # Publish by rename on the PVC so the queue only sees complete pairs.
    if chmod g+rwx "$stage" &&
        save_database nb "$stage/nb" &&
        save_database sb "$stage/sb" &&
        printf '%s\n' nb.backup.gz sb.backup.gz > "$stage/complete" &&
        { [[ "$SWIFT_TEMPAUTH_UPLOAD" == "true" ]] || touch "$stage/.local-only"; } &&
        [[ ! -e "$PAIRS_DIR/$pair_id" ]] &&
        mv -- "$stage" "$PAIRS_DIR/$pair_id"
    then
        log_line INFO "Saved backup pair $pair_id"
        return 0
    fi
    find "$stage" -depth -delete
    return 1
}

run_snapshot() {
    PHASE="snapshot"
    init_metrics
    trap finalize_and_upload_metrics EXIT
    trap 'exit 1' INT TERM HUP

    increment run_count
    timestamp_metric run_timestamp

    if mkdir -p "$PAIRS_DIR" && cleanup_backups && save_pair
    then
        if [[ "$SWIFT_TEMPAUTH_UPLOAD" != "true" ]] ||
            touch "$SNAPSHOT_STATUS_DIR/succeeded"
        then
            increment save_pairs_to_disk_success_count
            timestamp_metric save_pairs_to_disk_success_timestamp
            return 0
        fi
        log_line ERROR "Unable to pass snapshot status to uploader"
    fi

    log_line ERROR "Unable to save a complete OVN backup pair"
    increment save_pairs_to_disk_failure_count
    timestamp_metric save_pairs_to_disk_failure_timestamp
    # The uploader reports the missing success marker after draining the queue.
    [[ "$SWIFT_TEMPAUTH_UPLOAD" == "true" ]]
}

upload_object() {
    local file="$1" object="$2" delete_at="$3"
    if "$SWIFT" upload "$CONTAINER" --object-name "$object" -H "X-Delete-At:$delete_at" - < "$file"
    then
        log_line INFO "Uploaded $object"
        return 0
    fi
    log_line ERROR "Failed to upload $object to $CONTAINER"
    return 1
}

upload_pair() {
    local pair="$1" prefix="pairs/${1##*/}" delete_at failed=0
    if [[ ! -s "$pair/nb.backup.gz" || ! -s "$pair/sb.backup.gz" || ! -s "$pair/complete" ]]
    then
        log_line ERROR "Incomplete queued pair $pair"
        return 1
    fi
    delete_at=$(( $(date +%s) + RETENTION_DAYS * 86400 ))
    upload_object "$pair/nb.backup.gz" "$prefix/nb.backup.gz" "$delete_at" || failed=1
    upload_object "$pair/sb.backup.gz" "$prefix/sb.backup.gz" "$delete_at" || failed=1
    [[ "$failed" == 0 ]] || return 1
    upload_object "$pair/complete" "$prefix/complete" "$delete_at" || return 1
    touch "$pair/.uploaded"
}

run_upload() {
    PHASE="upload"
    SWIFT="/var/lib/openstack/bin/swift"
    init_metrics
    trap finalize_and_upload_metrics EXIT
    trap 'exit 1' INT TERM HUP

    increment upload_attempt_count
    timestamp_metric upload_attempt_timestamp

    # Swift POST creates the container when absent and succeeds harmlessly when
    # it already exists. Treat any failure as fatal before attempting uploads.
    if ! "$SWIFT" post "$CONTAINER"
    then
        log_line ERROR "Unable to access or create Swift container $CONTAINER"
        increment upload_pairs_failure_count
        timestamp_metric upload_pairs_failure_timestamp
        return 1
    fi

    local pair result=0
    if [[ -e "$PAIRS_DIR" && ( ! -r "$PAIRS_DIR" || ! -x "$PAIRS_DIR" ) ]]
    then
        log_line ERROR "Unable to scan $PAIRS_DIR for backup pairs"
        increment upload_pairs_failure_count
        timestamp_metric upload_pairs_failure_timestamp
        return 1
    fi
    for pair in "$PAIRS_DIR"/pair-*
    do
        [[ -d "$pair" && ! -f "$pair/.uploaded" ]] || continue
        if upload_pair "$pair"
        then
            increment upload_pairs_success_count
            timestamp_metric upload_pairs_success_timestamp
        else
            log_line ERROR "Backup pair remains pending: $pair"
            increment upload_pairs_failure_count
            timestamp_metric upload_pairs_failure_timestamp
            result=1
        fi
    done

    if [[ ! -f "$SNAPSHOT_STATUS_DIR/succeeded" ]]
    then
        log_line ERROR "Current snapshot failed"
        result=1
    fi
    return "$result"
}

if [[ "$LOG_LEVEL" == "DEBUG" ]]
then
    set -x
fi

case "${1:-}" in
  snapshot)
    run_snapshot
    ;;
  upload)
    run_upload
    ;;
  *)
    echo "Usage: $0 {snapshot|upload}" >&2
    exit 2
    ;;
esac
