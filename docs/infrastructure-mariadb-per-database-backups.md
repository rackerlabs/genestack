# MariaDB Per-Database Backups

The `scripts/individual_mariadb_backup_cr_generator.sh` script creates one mariadb-operator `Backup` resource for each application database in the `mariadb-cluster` MariaDB cluster. Each database then gets its own schedule, storage and backup history, and can be restored on its own.

The default `mariadb-backup` resource in `base-kustomize/mariadb-cluster/base/mariadb-backup.yaml` dumps every database into one file (`--all-databases`). Per-database backups are an alternative to that resource. See [Retiring the all-databases backup](#retiring-the-all-databases-backup).

The script works the same way for Galera and Primary/Replica clusters.

## How it works

Each run does the following:

1. Finds the databases. It reads the root password from the Secret named in the MariaDB resource, then runs `SHOW DATABASES` inside a Ready MariaDB pod. The password goes in over stdin and never appears in command arguments. `information_schema`, `mysql`, `performance_schema`, `sys`, `test`, and anything in `EXCLUDE_DATABASES` are skipped.
2. Writes `mariadb-backup-<database>.yaml` into `mariadb-backups/` under the MariaDB base kustomization, for every database that doesn't have a `Backup` resource in the cluster yet. Database names are lowercased, and characters other than `a-z`, `0-9` and `-` become `-`, so `nova_api` becomes `mariadb-backup-nova-api`.
3. Rebuilds `mariadb-backups/kustomization.yaml` and adds `mariadb-backups` to the base `kustomization.yaml` if it isn't there yet.
4. Optionally writes one S3 patch per database into the S3 overlay.
5. Applies the generated resources, unless `AUTO_APPLY=false`.
6. Reports on the all-databases `mariadb-backup` resource, and optionally suspends it.

Each generated `Backup` uses the same settings as the all-databases backup, with these differences:

| Setting | Value |
| --- | --- |
| `spec.databases` | The single database |
| `spec.args` | `--single-transaction --routines --triggers --events --verbose` |
| `spec.schedule.cron` | `SCHEDULE`, offset by `SCHEDULE_STAGGER_MINUTES` per database |
| `spec.storage` | A PVC of `PVC_SIZE` (replaced by S3 when the S3 overlay is used) |
| `spec.nodeSelector` | `openstack-control-plane: enabled` |
| Labels | `app.kubernetes.io/managed-by: mariadb-backup-discovery`, plus instance, component and name labels |

Service account (`backup`), compression (`gzip`), resource requests and limits, and pod anti-affinity match `mariadb-backup.yaml`.

!!! info "Which files the script manages"

    The script only includes, overwrites or deletes manifests that carry the `app.kubernetes.io/managed-by: mariadb-backup-discovery` label. It only deletes live `Backup` resources with that label. Your own files in `mariadb-backups/` are ignored, even if they follow the `mariadb-backup-*.yaml` naming. A Backup resource that already exists is never regenerated or changed.

!!! note "Base kustomization change"

    After the first run, the MariaDB base kustomization includes `mariadb-backups`. Any later `kubectl apply -k` of the base, the `galera` kustomization, or an overlay built on them also applies the per-database `Backup` resources.

## Prerequisites

- `kubectl` access to the `openstack` namespace, and `jq` on the host running the script.
- The `mariadb-cluster` MariaDB resource is deployed, with at least one Ready pod.
- The `backup` service account from the base kustomization exists.
- For S3 storage, the `mariadb-backup-secrets` Secret has `access-key-id` and `secret-access-key` set. See the credentials section of [MariaDB Restore Procedures with Swift Tempauth](mariadb-backuprestore-from-tempauth.md).

## Usage

Run the script from the Genestack checkout on the deployment host:

``` shell
/opt/genestack/scripts/individual_mariadb_backup_cr_generator.sh --help
```

### Generate and apply PVC-based backups

``` shell
/opt/genestack/scripts/individual_mariadb_backup_cr_generator.sh
```

### Generate without applying

``` shell
AUTO_APPLY=false /opt/genestack/scripts/individual_mariadb_backup_cr_generator.sh

kubectl kustomize /opt/genestack/base-kustomize/mariadb-cluster/base/mariadb-backups
kubectl apply -k /opt/genestack/base-kustomize/mariadb-cluster/base/mariadb-backups
```

### Store backups in S3

The S3 overlay (default `/etc/genestack/kustomize/mariadb-cluster/overlay`) must already contain a `kustomization.yaml` with a `resources:` section. The script writes `patches/mariadb-backup-<database>-s3.yaml` files and adds matching `patches:` entries. It never changes `resources:`.

Each database is stored under its own prefix, `s3://<S3_BUCKET>/<S3_PREFIX_BASE>/<database>/`.

``` shell
GENERATE_S3_PATCHES=true \
AUTO_APPLY=false \
S3_ENDPOINT="<swift-s3-endpoint-without-scheme>" \
S3_REGION="<region>" \
S3_BUCKET="mariadb-backups" \
/opt/genestack/scripts/individual_mariadb_backup_cr_generator.sh

kubectl kustomize /etc/genestack/kustomize/mariadb-cluster/overlay
kubectl apply -k /etc/genestack/kustomize/mariadb-cluster/overlay
```

!!! warning "Use `AUTO_APPLY=false` with S3"

    The operator does not allow `spec.storage` to change on an existing `Backup`. With `AUTO_APPLY=true`, the script applies the PVC version first, and the S3 patch can no longer be applied to that resource. Generate with `AUTO_APPLY=false`, then apply the overlay.

    To move an existing per-database backup from PVC to S3, delete its `Backup` resource, run the command above, and apply the overlay.

The script exits before writing anything if the Secret or either key is missing.

`S3_ENDPOINT`, `S3_REGION` and `S3_BUCKET` are written into the patch files as plain values. The operator's `Backup` resource has no Secret reference for these fields; only the access keys can come from a Secret.

### Exclude databases

``` shell
EXCLUDE_DATABASES="cloudkitty,gnocchi" /opt/genestack/scripts/individual_mariadb_backup_cr_generator.sh
```

To permanently stop backing up a database, set `EXCLUDE_DATABASES` on every run. Deleting its `Backup` resource is not enough, because the next run recreates it while the database exists.

### Clean up backups for dropped databases

If a database no longer exists, or is newly excluded, the script prints a warning and leaves its `Backup` running. To remove it:

``` shell
PRUNE_ORPHANED_BACKUPS=true /opt/genestack/scripts/individual_mariadb_backup_cr_generator.sh
```

Pruning deletes the manifest, the live `Backup` resource (only if it has the managed-by label), the S3 patch file and its overlay `patches:` entry. The S3 cleanup runs even without `GENERATE_S3_PATCHES=true`, so the overlay keeps building.

!!! danger

    Deleting a `Backup` resource is hard to undo. Run without `PRUNE_ORPHANED_BACKUPS` first and check the warning lists only the databases you expect.

### Retiring the all-databases backup

The `mariadb-backup` resource keeps running `--all-databases` next to the per-database backups, which doubles dump load and storage. Once every discovered database has its own live `Backup`, the script recommends retiring it. To suspend it:

``` shell
SUSPEND_LEGACY_BACKUP=true /opt/genestack/scripts/individual_mariadb_backup_cr_generator.sh
```

The script never suspends it while any database is still missing a per-database `Backup`. Suspending sets `spec.schedule.suspend: true`. The resource and its existing backups stay, so the restore steps in [MariaDB Operations](infrastructure-mariadb-ops.md#restore-using-the-mariadb-crd) still work for older backups.

To resume it:

``` shell
kubectl -n openstack patch backups.k8s.mariadb.com mariadb-backup \
    --type merge -p '{"spec":{"schedule":{"suspend":false}}}'
```

To retire it permanently, remove `mariadb-backup.yaml` from the MariaDB kustomization your site deploys.

## Configuration

All settings are environment variables.

| Variable | Default | Description |
| --- | --- | --- |
| `MARIADB_BASE_DIR` | `/opt/genestack/base-kustomize/mariadb-cluster/base` | Kustomization that `mariadb-backups` is added to. The `galera` kustomization includes `../base`, so the default covers both topologies. |
| `BACKUP_DIR` | `$MARIADB_BASE_DIR/mariadb-backups` | Where generated manifests are written. |
| `SCHEDULE` | `0 0 * * *` | Base cron schedule. |
| `SCHEDULE_STAGGER_MINUTES` | `5` | Minutes between consecutive databases' backups. |
| `PVC_SIZE` | `1Gi` | PVC size per database. |
| `AUTO_APPLY` | `true` | Apply generated resources with `kubectl apply -k`. |
| `EXCLUDE_DATABASES` | empty | Comma or space separated databases to skip. |
| `PRUNE_ORPHANED_BACKUPS` | `false` | Delete script-managed backups for databases that no longer exist. |
| `SUSPEND_LEGACY_BACKUP` | `false` | Suspend the all-databases backup once every database is covered. |
| `LEGACY_BACKUP_NAME` | `mariadb-backup` | Name of the all-databases `Backup`. |
| `GENERATE_S3_PATCHES` | `false` | Write per-database S3 overlay patches. |
| `S3_OVERLAY_DIR` | `/etc/genestack/kustomize/mariadb-cluster/overlay` | S3 overlay directory. |
| `S3_ENDPOINT` | empty | S3 endpoint. Required with `GENERATE_S3_PATCHES=true`. |
| `S3_REGION` | empty | S3 region. Required with `GENERATE_S3_PATCHES=true`. |
| `S3_BUCKET` | empty | S3 bucket. Required with `GENERATE_S3_PATCHES=true`. |
| `S3_PREFIX_BASE` | `cron` | Prefix before the database name. |
| `S3_SECRET_NAME` | `mariadb-backup-secrets` | Secret holding `access-key-id` and `secret-access-key`. |

## Scheduling

The first database (in alphabetical order) runs at `SCHEDULE`, the next one `SCHEDULE_STAGGER_MINUTES` later, and so on. With the defaults and three databases, the schedules are `0 0`, `5 0` and `10 0`. A database keeps the same offset on every run, even when other databases are skipped.

- Staggering needs a fixed minute and hour, such as `30 1 * * *`. For schedules like `*/15 * * * *` or `0 */6 * * *`, staggering is turned off and every database uses `SCHEDULE` unchanged.
- The script exits before writing anything if the last database's backup would start after midnight, which would move it to the next day. The error shows the largest `SCHEDULE_STAGGER_MINUTES` that fits. Use an earlier `SCHEDULE` or a smaller stagger.

!!! info "Dumps run against the primary"

    Logical `Backup` resources have no setting to choose a replica. For Galera and Primary/Replica clusters, mariadb-operator always connects `mariadb-dump` to the `mariadb-cluster-primary` service, the same as the all-databases backup. Staggering spreads the dumps out over time so they don't all run at once. If backups must come from a replica, use a `PhysicalBackup` with `target: Replica`, which this script does not generate.

## Running a backup now

Each `Backup` creates a CronJob with the same name:

``` shell
kubectl -n openstack create job --from=cronjob/mariadb-backup-keystone \
    mariadb-backup-keystone-$(date +%s)
```

## Restoring a single database

The database must already exist with the correct charset and collation. See the tip in [Individual Database Restores](infrastructure-mariadb-ops.md#individual-database-restores).

!!! danger "The following command may lead to data loss"

    ``` shell
    cat <<EOF | kubectl -n openstack apply -f -
    apiVersion: k8s.mariadb.com/v1alpha1
    kind: Restore
    metadata:
      name: restore-keystone
    spec:
      mariaDbRef:
        name: mariadb-cluster
      backupRef:
        name: mariadb-backup-keystone
      database: keystone
    EOF
    ```

Add `targetRecoveryTime` to restore an older backup. For S3 backups, use the `s3` source from [MariaDB Restore Procedures with Swift Tempauth](mariadb-backuprestore-from-tempauth.md#step-1-configure-the-restore-crd) with `prefix: cron/<database>`.

## Testing

`scripts/tests/test-mariadb-backup-generator.sh` runs the script against a fake `kubectl` and checks the output with `kustomize build`. No cluster is needed. The `scripts-mariadb-backup-generator` workflow runs it, along with ShellCheck, on pull requests that change the script or `base-kustomize/mariadb-cluster/`.

``` shell
bash scripts/tests/test-mariadb-backup-generator.sh
```

??? example "Per-database backup generator: `/opt/genestack/scripts/individual_mariadb_backup_cr_generator.sh`"

    ``` shell
    --8<-- "scripts/individual_mariadb_backup_cr_generator.sh"
    ```
