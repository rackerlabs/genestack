# Trove PostgreSQL patches

Two fixes support PostgreSQL 19 replication on Trove `stable/2026.1`. Both are upstream bugs that also exist on `master`.

- Reviewable diff: `files/patches/postgres_replication_fixes.patch`
- Applied at image build by: `files/elements/debian-guest/pre-install.d/14-postgres-replication-fixes`

## pg_rewind on the host-NIC network

**Problem.** An instance created with `--nic net-id=...` runs its database container on the `database-network` Docker network (driver `docker-hostnic`) and owns the user-network address from `/etc/trove/eth1.json`. Upstream runs the `pg_rewind` container with host networking, which cannot reach that network. `openstack database instance promote` then fails and the old primary goes to `ERROR`:

```
Failed to run pg_rewind in container, error: 	Is the server running on that host and accepting TCP/IP connections?
```

Instances created without `--nic` are not affected.

**Change.**

- `utils/docker.py`: `run_container()` accepts `network_mode=constants.DOCKER_HOST_NIC_MODE` and runs the container on `database-network` with the `eth1.json` address. Other modes are unchanged.
- `datastore/postgres/service.py`: `pg_rewind()` uses that mode under the same condition as `start_db()` (`network_isolation` enabled and `eth1.json` present). It also logs the full output at debug level.

## Eject

**Problem.** `openstack database instance eject` calls `get_last_txn()` on every replica. Only the MySQL-family guest implements it, so every instance goes to `ERROR`:

```
oslo_messaging.rpc.dispatcher.NoSuchMethod: Endpoint does not support RPC method get_last_txn
```

Two more gaps follow that call:

- A failover detach (`for_failover=True`, used by promote, eject and replica rebuild) runs `pg_promote()` on every replica, so each becomes a primary on its own timeline.
- Eject re-attaches replicas without a restart, so the new `primary_conninfo` is never applied.

**Change.**

- `datastore/postgres/manager.py`:
  - `get_last_txn()` returns the primary host and the newest WAL position as an integer. LSN strings do not sort as text.
  - `attach_replica()` runs `pg_reload_conf()` when it does not restart. If the database is down, the failure is logged.
- `strategies/replication/postgresql.py`:
  - `detach_slave()` stays in standby on a failover detach.
  - `enable_as_master()` promotes the chosen standby before creating the replication user. It does nothing on an existing primary.
  - A plain `openstack database instance detach` still promotes.

Promote uses the same detach, so other replicas now stay in standby and follow the new primary instead of being promoted and re-attached.

## Applying

The element edits `/opt/guest-agent` before install, using anchored Python edits because `patch(1)` is missing in the DIB chroot. Edits are idempotent, and a missing anchor fails the build. Rebuild the image, then create new instances. Existing instances keep their old image.

```bash
ansible-playbook /opt/genestack/ansible/playbooks/trove-enablement-techpreview.yaml \
  --tags trove_image_build \
  -e trove_datastore_name=postgresql -e force_rebuild_image=true
```

## Verifying

- **Promote** (instances with `--nic`). The old primary rejoins as a replica. Its `/var/log/trove/guest-agent.log` shows `Running pg_rewind in container (network_mode: docker-hostnic)`.
- **Eject.** All instances return to `ACTIVE`/`HEALTHY`, and each replica logs `Last txn: primary <host>, WAL position <n>`. On each former replica, run `sudo docker exec database psql -U postgres -Atc "SELECT pg_is_in_recovery()"`. Only the chosen one returns `f`. The old primary is untouched and may still be running.
