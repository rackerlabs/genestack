#!/bin/bash

# The Swift client image runs as GID 42424. Files created by the root-running
# snapshot container must remain writable through the Pod's fsGroup.
umask 0002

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

run_snapshot() {
    PHASE="snapshot"
    init_metrics
    trap finalize_and_upload_metrics EXIT INT TERM HUP

    increment run_count
    timestamp_metric run_timestamp

    # Delete old backup files on volume.
    cd "$BACKUP_DIR" || exit 2
    [[ -e "$BACKUP_DIR/last_upload" ]] || touch "$BACKUP_DIR/last_upload" || exit 3
    find "$BACKUP_DIR" -type f \
        \( -name "*.backup" -o -name "*.backup.gz" \) \
        -ctime +"$RETENTION_DAYS" -delete

    # Make a backup in YYYY/MM/DD directory in $BACKUP_DIR.
    YMD="$(date +"%Y/%m/%d")"
    # kubectl-ko creates backups in $PWD, so we cd first.
    mkdir -p "$YMD" && cd "$YMD" || exit 2

    # Treat creating and compressing both backups as one operation. If any step
    # fails, increment the failure count and return a nonzero status.
    FAILED=false
    if ! /kube-ovn/kubectl-ko nb backup
    then
        log_line ERROR "nb backup failed"
        FAILED=true
    fi
    if ! /kube-ovn/kubectl-ko sb backup
    then
        log_line ERROR "sb backup failed"
        FAILED=true
    fi
    # Compress the OVN backups, if created successfully, before uploading.
    while IFS= read -r -d '' file
    do
        if gzip "$file"
        then
          log_line INFO "$file compressed successfully to ${file}.gz"
        else
          log_line ERROR "Error compressing $file"
          FAILED=true
        fi
    done < <(find . -type f -name "*.backup" -print0)

    if [[ "$FAILED" == "true" ]]
    then
        increment save_pairs_to_disk_failure_count
        timestamp_metric save_pairs_to_disk_failure_timestamp
    else
        increment save_pairs_to_disk_success_count
        timestamp_metric save_pairs_to_disk_success_timestamp
    fi

    [[ "$FAILED" != "true" ]]
}

run_upload() {
    PHASE="upload"
    SWIFT="/var/lib/openstack/bin/swift"
    init_metrics
    trap finalize_and_upload_metrics EXIT INT TERM HUP

    cd "$BACKUP_DIR" || exit 2
    increment upload_attempt_count
    timestamp_metric upload_attempt_timestamp

    upload_failed() {
        log_line ERROR "$1"
        increment upload_pairs_failure_count
        timestamp_metric upload_pairs_failure_timestamp
    }

    # Swift POST creates the container when absent and succeeds harmlessly when
    # it already exists. Treat any failure as fatal before attempting uploads.
    if ! $SWIFT post "$CONTAINER"
    then
        upload_failed "Unable to access or create Swift container $CONTAINER"
        return 1
    fi

    local UPLOAD_LIST
    if ! UPLOAD_LIST=$(mktemp)
    then
        upload_failed "Unable to create temporary upload list"
        return 1
    fi

    # Finish the scan before uploading so a partial result cannot advance the marker.
    if ! find . -type f -name "*.backup.gz" -newer "$BACKUP_DIR/last_upload" -print0 > "$UPLOAD_LIST"
    then
        rm -f -- "$UPLOAD_LIST"
        upload_failed "Unable to scan $BACKUP_DIR for backups to upload"
        return 1
    fi
    if [[ ! -s "$UPLOAD_LIST" ]]
    then
        rm -f -- "$UPLOAD_LIST"
        log_line INFO "No backups to upload"
        return 0
    fi

    # upload_file uploads $1 to the container.
    upload_file() {
        local FILE="$1"
        local OBJECT_NAME="${FILE#./}"
        # Delete the Swift object RETENTION_DAYS after upload.
        local DELETE_AFTER=$((RETENTION_DAYS * 86400))
        if $SWIFT upload "$CONTAINER" --object-name "$OBJECT_NAME" -H "X-Delete-After:$DELETE_AFTER" - < "$FILE"
        then
          log_line INFO "SUCCESSFUL UPLOAD $FILE as object $OBJECT_NAME to container $CONTAINER"
        else
          log_line ERROR "FAILURE API swift exited $? uploading $FILE as $OBJECT_NAME to container $CONTAINER"
          FAILED_UPLOAD=true
        fi
    }

    FAILED_UPLOAD=false
    while IFS= read -r -d '' file
    do
        upload_file "$file"
    done < "$UPLOAD_LIST"
    rm -f -- "$UPLOAD_LIST"

    if [[ "$FAILED_UPLOAD" == "true" ]]
    then
        increment upload_pairs_failure_count
        timestamp_metric upload_pairs_failure_timestamp
        return 1
    fi
    if ! touch "$BACKUP_DIR/last_upload"
    then
        upload_failed "Unable to update $BACKUP_DIR/last_upload"
        return 1
    fi

    increment upload_pairs_success_count
    timestamp_metric upload_pairs_success_timestamp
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
