#!/usr/bin/env bash
# Offline functional tests for scripts/individual_mariadb_backup_cr_generator.sh.
#
# Runs the generator against a fake kubectl (no cluster needed) and a
# throwaway copy of base-kustomize/mariadb-cluster, then checks the
# generated Kustomize layout with `kustomize build`.
#
# Requirements: bash, jq, kustomize, base64, awk, grep, sed.
#
# Usage:
#   scripts/tests/test-mariadb-backup-generator.sh
#   SCRIPT_UNDER_TEST=path/to/script.sh scripts/tests/test-mariadb-backup-generator.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT_UNDER_TEST="${SCRIPT_UNDER_TEST:-$REPO_ROOT/scripts/individual_mariadb_backup_cr_generator.sh}"
KUSTOMIZE_SRC="$REPO_ROOT/base-kustomize/mariadb-cluster"
ROOT_PW="Test-Root-Pw_42"

for tool in jq kustomize base64 awk grep sed; do
    command -v "$tool" >/dev/null 2>&1 || { echo "missing required tool: $tool" >&2; exit 1; }
done
[ -f "$SCRIPT_UNDER_TEST" ] || { echo "script under test not found: $SCRIPT_UNDER_TEST" >&2; exit 1; }
[ -d "$KUSTOMIZE_SRC" ] || { echo "kustomize source not found: $KUSTOMIZE_SRC" >&2; exit 1; }

WORK_ROOT="$(mktemp -d)"
trap 'rm -rf "$WORK_ROOT"' EXIT
FAKE_BIN="$WORK_ROOT/bin"

# --------------------------------------------------------------------
# Clean starting point for every case. Use the committed tree (git HEAD)
# rather than the working tree, so local edits or output from a real run
# of the generator (e.g. with /opt/genestack as the checkout) can't leak
# into the tests. Then strip any generator output, in case it was
# committed.
# --------------------------------------------------------------------
PRISTINE_ROOT="$WORK_ROOT/pristine"
PRISTINE_SRC="$PRISTINE_ROOT/base-kustomize/mariadb-cluster"
mkdir -p "$PRISTINE_ROOT"
if git -C "$REPO_ROOT" rev-parse --verify -q HEAD >/dev/null 2>&1 &&
    [ -n "$(git -C "$REPO_ROOT" ls-files base-kustomize/mariadb-cluster)" ]; then
    git -C "$REPO_ROOT" archive HEAD base-kustomize/mariadb-cluster | tar -x -C "$PRISTINE_ROOT"
    if ! git -C "$REPO_ROOT" diff --quiet HEAD -- base-kustomize/mariadb-cluster ||
        [ -n "$(git -C "$REPO_ROOT" ls-files --others --exclude-standard base-kustomize/mariadb-cluster)" ]; then
        echo "NOTE: ignoring uncommitted changes under base-kustomize/mariadb-cluster; tests use git HEAD."
        echo "      See: git -C \"$REPO_ROOT\" status base-kustomize/mariadb-cluster"
    fi
else
    mkdir -p "$(dirname "$PRISTINE_SRC")"
    cp -R "$KUSTOMIZE_SRC" "$PRISTINE_SRC"
fi
rm -rf "$PRISTINE_SRC/base/mariadb-backups"
grep -vE '^[[:space:]]*-[[:space:]]*mariadb-backups[[:space:]]*$' "$PRISTINE_SRC/base/kustomization.yaml" \
    > "$WORK_ROOT/base-kustomization.yaml"
mv "$WORK_ROOT/base-kustomization.yaml" "$PRISTINE_SRC/base/kustomization.yaml"

PASSES=0
FAILURES=0
CASE_DIR=""
LAST_RC=0

pass() { PASSES=$((PASSES + 1)); echo "  PASS: $*"; }
fail() { FAILURES=$((FAILURES + 1)); echo "  FAIL: $*"; }
check() {
    local desc="$1"
    shift
    if "$@"; then pass "$desc"; else fail "$desc"; fi
}
file_has() { grep -qE -- "$2" "$1"; }
file_lacks() { ! grep -qE -- "$2" "$1"; }
rc_is() { [ "$LAST_RC" -eq "$1" ]; }
rc_nonzero() { [ "$LAST_RC" -ne 0 ]; }
path_exists() { [ -e "$1" ]; }
path_missing() { [ ! -e "$1" ]; }
no_manifests_in() { ! ls "$1"/mariadb-backup-*.yaml >/dev/null 2>&1; }
count_is() { [ "$(grep -cE -- "$2" "$1" || true)" -eq "$3" ]; }

# --------------------------------------------------------------------
# Fake kubectl. State lives in $FAKE_KUBE_STATE:
#   mariadb             present => MariaDB CR exists
#   galera              "true" => spec.galera.enabled=true
#   root-password       expected root password (must arrive on stdin)
#   databases           SHOW DATABASES output
#   secrets/<name>.json Secret objects
#   backups/<name>      live Backup CR; content = managed-by label value
#   backups/<name>.suspend  spec.schedule.suspend value
#   kubectl.log         argv of every call
# --------------------------------------------------------------------
write_fake_kubectl() {
    mkdir -p "$FAKE_BIN"
    cat > "$FAKE_BIN/kubectl" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
S="${FAKE_KUBE_STATE:?FAKE_KUBE_STATE must be set}"
printf '%s\n' "$*" >> "$S/kubectl.log"

unsupported() { echo "fake kubectl: unsupported call: $*" >&2; exit 99; }

if [ "${1:-}" = "-n" ]; then shift 2; fi
verb="${1:-}"
shift || true

output=""; kdir=""; patch=""; kind=""; name=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) output="$2"; shift 2 ;;
        -k) kdir="$2"; shift 2 ;;
        -p) patch="$2"; shift 2 ;;
        -l|--type) shift 2 ;;
        -i|--ignore-not-found) shift ;;
        --) shift; break ;;
        *)
            if [ -z "$kind" ]; then kind="$1"; elif [ -z "$name" ]; then name="$1"; fi
            shift ;;
    esac
done

backup_names() {
    local f
    for f in "$S"/backups/*; do
        [ -e "$f" ] || continue
        case "$f" in *.suspend) continue ;; esac
        basename "$f"
    done
}

case "$verb" in
    get)
        case "$kind" in
            namespace) [ "$name" = "openstack" ] ;;
            mariadb)
                [ -f "$S/mariadb" ] || { echo "Error from server (NotFound)" >&2; exit 1; }
                case "$output" in
                    "") ;;
                    *galera.enabled*) cat "$S/galera" 2>/dev/null || true ;;
                    *rootPasswordSecretKeyRef.name*) printf 'mariadb' ;;
                    *rootPasswordSecretKeyRef.key*) printf 'root-password' ;;
                    *) unsupported "get mariadb -o $output" ;;
                esac ;;
            pods)
                printf '%s\n' '{"items":[{"metadata":{"name":"mariadb-cluster-0"},"status":{"containerStatuses":[{"ready":true}]}}]}' ;;
            secret)
                [ -f "$S/secrets/$name.json" ] ||
                    { echo "Error from server (NotFound): secrets \"$name\" not found" >&2; exit 1; }
                cat "$S/secrets/$name.json" ;;
            backups.k8s.mariadb.com)
                if [ -z "$name" ]; then
                    backup_names | tr '\n' ' '
                else
                    [ -f "$S/backups/$name" ] || { echo "Error from server (NotFound)" >&2; exit 1; }
                    case "$output" in
                        "") ;;
                        *managed-by*) cat "$S/backups/$name" ;;
                        *suspend*) cat "$S/backups/$name.suspend" 2>/dev/null || true ;;
                        *) unsupported "get backup -o $output" ;;
                    esac
                fi ;;
            *) unsupported "get $kind" ;;
        esac ;;
    exec)
        # Discovery must pass the root password on stdin, never in argv.
        password=""
        IFS= read -r password || true
        [ "$password" = "$(cat "$S/root-password")" ] ||
            { echo "fake kubectl: wrong root password on stdin" >&2; exit 1; }
        cat "$S/databases" ;;
    delete)
        [ "$kind" = "backups.k8s.mariadb.com" ] || unsupported "delete $kind"
        rm -f "$S/backups/$name" "$S/backups/$name.suspend" ;;
    patch)
        [ -f "$S/backups/$name" ] || { echo "Error from server (NotFound)" >&2; exit 1; }
        case "$patch" in
            *'"suspend":true'*) printf 'true' > "$S/backups/$name.suspend" ;;
            *'"suspend":false'*) printf 'false' > "$S/backups/$name.suspend" ;;
            *) unsupported "patch $patch" ;;
        esac ;;
    apply)
        [ -n "$kdir" ] || unsupported "apply without -k"
        # Register every rendered Backup as a live CR with its managed-by label.
        kustomize build "$kdir" | awk '
            function flush() { if (kind == "Backup" && name != "") print name "|" mb; kind = ""; name = ""; mb = "" }
            /^---$/ { flush(); next }
            /^kind: / { kind = substr($0, 7) }
            /^  name: / && name == "" { name = substr($0, 9) }
            /^    app\.kubernetes\.io\/managed-by: / { mb = substr($0, index($0, ": ") + 2) }
            END { flush() }
        ' | while IFS='|' read -r n m; do
            printf '%s' "$m" > "$S/backups/$n"
        done ;;
    *) unsupported "$verb" ;;
esac
FAKE
    chmod +x "$FAKE_BIN/kubectl"
}

# Fresh scenario: copy of the repo's mariadb-cluster kustomize tree, an
# S3 overlay on top of base, and a fake cluster that already runs the
# legacy all-databases "mariadb-backup" CR.
new_case() {
    CASE_DIR="$WORK_ROOT/$1"
    echo
    echo "== $1"
    mkdir -p "$CASE_DIR/state/secrets" "$CASE_DIR/state/backups"
    cp -R "$PRISTINE_SRC" "$CASE_DIR/mariadb-cluster"
    mkdir -p "$CASE_DIR/mariadb-cluster/overlay"
    printf 'resources:\n  - ../base\n' > "$CASE_DIR/mariadb-cluster/overlay/kustomization.yaml"
    : > "$CASE_DIR/state/mariadb"
    : > "$CASE_DIR/state/kubectl.log"
    printf '%s' "$ROOT_PW" > "$CASE_DIR/state/root-password"
    printf '{"data":{"root-password":"%s"}}\n' "$(printf '%s' "$ROOT_PW" | base64)" \
        > "$CASE_DIR/state/secrets/mariadb.json"
    printf '%s\n' information_schema keystone mysql nova nova_api performance_schema sys test \
        > "$CASE_DIR/state/databases"
    printf '' > "$CASE_DIR/state/backups/mariadb-backup"
}

add_s3_secret() {
    local access="${1-QUtJQQ==}"
    printf '{"data":{"access-key-id":"%s","secret-access-key":"c2VjcmV0"}}\n' "$access" \
        > "$CASE_DIR/state/secrets/mariadb-backup-secrets.json"
}

S3_ENV=(GENERATE_S3_PATCHES=true S3_ENDPOINT=s3.example.com S3_REGION=region-1 S3_BUCKET=mariadb-backups)

# run_generator [VAR=value ...] [-- script-args ...]
run_generator() {
    local env_args=() script_args=()
    while [ "$#" -gt 0 ]; do
        if [ "$1" = "--" ]; then shift; script_args=("$@"); break; fi
        env_args+=("$1")
        shift
    done
    LAST_RC=0
    env PATH="$FAKE_BIN:$PATH" \
        FAKE_KUBE_STATE="$CASE_DIR/state" \
        MARIADB_BASE_DIR="$CASE_DIR/mariadb-cluster/base" \
        S3_OVERLAY_DIR="$CASE_DIR/mariadb-cluster/overlay" \
        ${env_args[@]+"${env_args[@]}"} \
        bash ${BASH_FLAGS:+"$BASH_FLAGS"} "$SCRIPT_UNDER_TEST" ${script_args[@]+"${script_args[@]}"} \
        > "$CASE_DIR/out.log" 2>&1 || LAST_RC=$?
}

# build <kustomize dir relative to mariadb-cluster> -> $CASE_DIR/rendered.yaml
build() {
    kustomize build "$CASE_DIR/mariadb-cluster/$1" > "$CASE_DIR/rendered.yaml" 2> "$CASE_DIR/build.err"
}

# doc <kind> <name> -> $CASE_DIR/doc.yaml (one rendered object)
doc() {
    awk -v K="$1" -v N="$2" '
        function flush() { if (kind == K && name == N) printf "%s", buf; buf = ""; kind = ""; name = "" }
        /^---$/ { flush(); next }
        { buf = buf $0 "\n" }
        /^kind: / { kind = substr($0, 7) }
        /^  name: / && name == "" { name = substr($0, 9) }
        END { flush() }
    ' "$CASE_DIR/rendered.yaml" > "$CASE_DIR/doc.yaml"
    [ -s "$CASE_DIR/doc.yaml" ]
}

doc_has() { file_has "$CASE_DIR/doc.yaml" "$1"; }
doc_lacks() { file_lacks "$CASE_DIR/doc.yaml" "$1"; }
out_has() { file_has "$CASE_DIR/out.log" "$1"; }
out_lacks() { file_lacks "$CASE_DIR/out.log" "$1"; }
live_backup() { [ -f "$CASE_DIR/state/backups/$1" ]; }
no_live_backup() { [ ! -f "$CASE_DIR/state/backups/$1" ]; }

show_failure_context() {
    if [ "$FAILURES" -gt "${1:-0}" ]; then
        echo "  --- generator output ($CASE_DIR/out.log) ---"
        sed 's/^/  | /' "$CASE_DIR/out.log" | tail -n 40
    fi
}

write_fake_kubectl

BACKUPS_DIR_REL="base/mariadb-backups"

# --------------------------------------------------------------------
new_case "help-and-arguments"
before=$FAILURES
run_generator -- --help
check "--help exits 0" rc_is 0
check "--help prints usage" out_has '^Usage: '
run_generator -- --bogus
check "unknown argument exits non-zero" rc_nonzero
show_failure_context "$before"

# --------------------------------------------------------------------
new_case "first-run-replication"
before=$FAILURES
run_generator
check "exits 0" rc_is 0
check "detects Primary/Replica" out_has 'Detected topology: Primary/Replica'
check "base kustomization builds" build base
for name in keystone nova nova-api; do
    check "renders Backup mariadb-backup-$name" doc Backup "mariadb-backup-$name"
done
for sysdb in information-schema mysql performance-schema sys test; do
    check "no Backup for system database $sysdb" path_missing "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/mariadb-backup-$sysdb.yaml"
done
doc Backup mariadb-backup-keystone || true
check "keystone: databases = [keystone]" doc_has '^  - keystone$'
check "keystone: --routines" doc_has '^  - --routines$'
check "keystone: --triggers" doc_has '^  - --triggers$'
check "keystone: --events" doc_has '^  - --events$'
check "keystone: --single-transaction" doc_has '^  - --single-transaction$'
check "keystone: no --all-databases" doc_lacks 'all-databases'
check "keystone: nodeSelector openstack-control-plane" doc_has '^    openstack-control-plane: enabled$'
check "keystone: managed-by label" doc_has '^    app\.kubernetes\.io/managed-by: mariadb-backup-discovery$'
check "keystone: schedule 0 0 * * *" doc_has 'cron: "?0 0 \* \* \*"?$'
doc Backup mariadb-backup-nova || true
check "nova: schedule staggered to 5 0" doc_has 'cron: "?5 0 \* \* \*"?$'
doc Backup mariadb-backup-nova-api || true
check "nova-api: databases = [nova_api]" doc_has '^  - nova_api$'
check "nova-api: schedule staggered to 10 0" doc_has 'cron: "?10 0 \* \* \*"?$'
check "legacy mariadb-backup still rendered" doc Backup mariadb-backup
check "AUTO_APPLY created live CRs" live_backup mariadb-backup-nova-api
check "root password never passed in kubectl argv" file_lacks "$CASE_DIR/state/kubectl.log" "$ROOT_PW"
check "recommends retiring legacy Backup" out_has 'RECOMMENDATION: legacy Backup CR'
check "legacy Backup not suspended without opt-in" path_missing "$CASE_DIR/state/backups/mariadb-backup.suspend"
show_failure_context "$before"

# Rerun in the same case: round-1 regression (kustomize broke on run 2).
echo "-- rerun"
before=$FAILURES
run_generator
check "rerun exits 0" rc_is 0
check "rerun generates nothing new" out_has 'Nothing new to generate'
check "base still builds after rerun" build base
check "rerun keeps keystone Backup" doc Backup mariadb-backup-keystone
check "rerun keeps nova-api Backup" doc Backup mariadb-backup-nova-api
check "nested kustomization lists 3 manifests" count_is "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/kustomization.yaml" '^  - mariadb-backup-.*\.yaml$' 3
show_failure_context "$before"

# --------------------------------------------------------------------
new_case "galera"
before=$FAILURES
printf 'true' > "$CASE_DIR/state/galera"
run_generator
check "exits 0" rc_is 0
check "detects Galera" out_has 'Detected topology: Galera'
check "no false warning about galera -> ../base wiring" out_lacks 'WARNING: Galera cluster detected'
check "galera kustomization builds" build galera
check "galera renders keystone Backup" doc Backup mariadb-backup-keystone
check "galera renders nova-api Backup" doc Backup mariadb-backup-nova-api
show_failure_context "$before"

# --------------------------------------------------------------------
new_case "xtrace-guard"
before=$FAILURES
BASH_FLAGS="-x" run_generator AUTO_APPLY=false
check "exits 0 under bash -x" rc_is 0
check "root password not printed under bash -x" out_lacks "$ROOT_PW"
check "warns that xtrace was disabled" out_has 'xtrace disabled'
show_failure_context "$before"

# --------------------------------------------------------------------
new_case "exclude-databases"
before=$FAILURES
run_generator AUTO_APPLY=false EXCLUDE_DATABASES="nova,keystone"
check "exits 0" rc_is 0
check "keystone excluded" path_missing "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/mariadb-backup-keystone.yaml"
check "nova excluded" path_missing "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/mariadb-backup-nova.yaml"
check "nova_api still generated" path_exists "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/mariadb-backup-nova-api.yaml"
show_failure_context "$before"

# --------------------------------------------------------------------
new_case "s3-patches"
before=$FAILURES
add_s3_secret
run_generator AUTO_APPLY=false "${S3_ENV[@]}"
check "exits 0" rc_is 0
check "overlay builds" build overlay
doc Backup mariadb-backup-keystone || true
check "keystone: S3 prefix cron/keystone" doc_has '^      prefix: cron/keystone$'
check "keystone: S3 bucket" doc_has '^      bucket: mariadb-backups$'
check "keystone: S3 endpoint" doc_has '^      endpoint: s3\.example\.com$'
check "keystone: PVC storage replaced" doc_lacks 'persistentVolumeClaim'
doc Backup mariadb-backup-nova-api || true
check "nova-api: S3 prefix cron/nova-api" doc_has '^      prefix: cron/nova-api$'
doc Backup mariadb-backup || true
check "legacy Backup keeps PVC storage" doc_has 'persistentVolumeClaim'
run_generator AUTO_APPLY=false "${S3_ENV[@]}"
check "second S3 run exits 0" rc_is 0
check "no duplicate patches: entries" count_is "$CASE_DIR/mariadb-cluster/overlay/kustomization.yaml" 'path: patches/mariadb-backup-keystone-s3\.yaml' 1
check "overlay still builds" build overlay
show_failure_context "$before"

# --------------------------------------------------------------------
new_case "s3-preflight"
before=$FAILURES
run_generator AUTO_APPLY=false "${S3_ENV[@]}"
check "missing S3 Secret exits non-zero" rc_nonzero
check "missing S3 Secret is reported" out_has "S3 Secret 'mariadb-backup-secrets' not found"
check "nothing written when S3 Secret is missing" no_manifests_in "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL"
add_s3_secret ""
run_generator AUTO_APPLY=false "${S3_ENV[@]}"
check "empty access-key-id exits non-zero" rc_nonzero
check "empty access-key-id is reported" out_has "has no value for key 'access-key-id'"
run_generator AUTO_APPLY=false GENERATE_S3_PATCHES=true S3_REGION=r S3_BUCKET=b
check "missing S3_ENDPOINT exits non-zero" rc_nonzero
show_failure_context "$before"

# --------------------------------------------------------------------
new_case "prune-with-s3-flag-off"
before=$FAILURES
add_s3_secret
run_generator "${S3_ENV[@]}"
check "initial S3 run exits 0" rc_is 0
printf '%s\n' keystone mysql nova_api > "$CASE_DIR/state/databases"
run_generator
check "orphan warning run exits 0" rc_is 0
check "warns about orphaned nova" out_has 'no longer match a discovered database: nova$'
check "nova CR kept without PRUNE" live_backup mariadb-backup-nova
run_generator PRUNE_ORPHANED_BACKUPS=true
check "prune run exits 0" rc_is 0
check "nova manifest removed" path_missing "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/mariadb-backup-nova.yaml"
check "nova live CR deleted" no_live_backup mariadb-backup-nova
check "nova S3 patch removed although GENERATE_S3_PATCHES is off" path_missing "$CASE_DIR/mariadb-cluster/overlay/patches/mariadb-backup-nova-s3.yaml"
check "nova patches: entry removed" file_lacks "$CASE_DIR/mariadb-cluster/overlay/kustomization.yaml" 'mariadb-backup-nova-s3\.yaml'
check "nova-api patch kept" path_exists "$CASE_DIR/mariadb-cluster/overlay/patches/mariadb-backup-nova-api-s3.yaml"
check "nova-api patches: entry kept" file_has "$CASE_DIR/mariadb-cluster/overlay/kustomization.yaml" 'mariadb-backup-nova-api-s3\.yaml'
check "overlay builds after prune" build overlay
check "base builds after prune" build base
check "nova Backup gone from base" bash -c "! grep -q '^  name: mariadb-backup-nova$' '$CASE_DIR/rendered.yaml'"
show_failure_context "$before"

# --------------------------------------------------------------------
new_case "unmanaged-files-and-crs"
before=$FAILURES
mkdir -p "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL"
# Operator-owned file colliding with a generated name: must not be overwritten.
printf '# operator owned\n' > "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/mariadb-backup-keystone.yaml"
run_generator
check "exits 0" rc_is 0
check "operator-owned keystone file left alone" file_has "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/mariadb-backup-keystone.yaml" '^# operator owned$'
check "reports unmanaged keystone file" out_has 'is not managed by this script'
# Operator one-off manifest + live CR, no managed-by label.
cat > "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/mariadb-backup-db2-staging.yaml" <<'EOF'
apiVersion: k8s.mariadb.com/v1alpha1
kind: Backup
metadata:
  name: mariadb-backup-db2-staging
  namespace: openstack
EOF
printf '' > "$CASE_DIR/state/backups/mariadb-backup-db2-staging"
run_generator PRUNE_ORPHANED_BACKUPS=true
check "prune run exits 0" rc_is 0
check "one-off manifest not deleted" path_exists "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/mariadb-backup-db2-staging.yaml"
check "one-off live CR not deleted" live_backup mariadb-backup-db2-staging
check "one-off not treated as orphan" out_lacks 'Pruning orphaned backup: mariadb-backup-db2-staging'
check "one-off not in nested kustomization" file_lacks "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/kustomization.yaml" 'db2-staging'
check "unmanaged keystone not in nested kustomization" file_lacks "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL/kustomization.yaml" 'mariadb-backup-keystone\.yaml'
show_failure_context "$before"

# --------------------------------------------------------------------
new_case "stagger-midnight"
before=$FAILURES
run_generator AUTO_APPLY=false SCHEDULE="0 23 * * *" SCHEDULE_STAGGER_MINUTES=30
check "crossing midnight exits non-zero" rc_nonzero
check "crossing midnight is reported" out_has 'Stagger window crosses midnight'
check "suggests the largest stagger that fits" out_has 'SCHEDULE_STAGGER_MINUTES<=29'
check "nothing written when stagger crosses midnight" no_manifests_in "$CASE_DIR/mariadb-cluster/$BACKUPS_DIR_REL"
run_generator AUTO_APPLY=false SCHEDULE="0 23 * * *" SCHEDULE_STAGGER_MINUTES=29
check "largest fitting stagger exits 0" rc_is 0
check "base builds" build base
doc Backup mariadb-backup-nova-api || true
check "last backup lands at 23:58" doc_has 'cron: "?58 23 \* \* \*"?$'
show_failure_context "$before"

new_case "stagger-non-fixed-schedule"
before=$FAILURES
run_generator AUTO_APPLY=false SCHEDULE="*/15 * * * *"
check "exits 0" rc_is 0
check "warns staggering is disabled" out_has 'staggering is disabled'
check "base builds" build base
doc Backup mariadb-backup-nova-api || true
check "schedule left unchanged" doc_has "cron: [\"']?\*/15 \* \* \* \*[\"']?$"
show_failure_context "$before"

# --------------------------------------------------------------------
new_case "legacy-backup-suspend"
before=$FAILURES
run_generator AUTO_APPLY=false SUSPEND_LEGACY_BACKUP=true
check "exits 0" rc_is 0
check "does not suspend before per-database CRs exist" out_has 'Not suspending it: no live per-database Backup CR yet'
check "legacy not suspended yet" path_missing "$CASE_DIR/state/backups/mariadb-backup.suspend"
run_generator SUSPEND_LEGACY_BACKUP=true
check "apply + suspend run exits 0" rc_is 0
check "suspends legacy once every database is covered" file_has "$CASE_DIR/state/backups/mariadb-backup.suspend" '^true$'
run_generator SUSPEND_LEGACY_BACKUP=true
check "reports legacy already suspended" out_has "Legacy Backup CR 'mariadb-backup' is already suspended"
show_failure_context "$before"

# --------------------------------------------------------------------
echo
echo "Passed: $PASSES  Failed: $FAILURES"
[ "$FAILURES" -eq 0 ]
