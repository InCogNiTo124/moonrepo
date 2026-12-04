# Cosmos runbook

Procedures only; the reasoning lives in `writeups/postgres.md` and `README.md`.

## One-time bootstrap

1. **Bucket** (Hetzner console, deliberately outside Pulumi so no stack
   operation can ever touch the backups): create the `cosmos-prod-backups`
   Object Storage bucket in `fsn1` (a staging one comes later) plus an S3
   credential pair. The dev stack needs neither — its pgBackRest repo is a
   local posix disk.
2. **Prod secrets** (from `cosmos/`, with `PULUMI_CONFIG_PASSPHRASE` set):
   ```bash
   uv run pulumi -s prod config set --secret cosmos_master_seed "$(openssl rand -hex 32)"
   uv run pulumi -s prod config set --secret s3_access_key <key>
   uv run pulumi -s prod config set --secret s3_secret_key <secret>
   ```
   Commit the updated `Pulumi.prod.yaml`. (`s3_bucket` is already committed.)
3. **Password manager**: store the master seed, the Pulumi passphrase, and the
   S3 credentials. Losing the seed = the k3s datastore bootstrap and the
   pgBackRest repo become permanently undecryptable.

## Derived credentials

Everything except the S3 keys is derived from the seed (`cosmos/derive.py`):

```bash
uv run pulumi -s prod config get cosmos_master_seed | uv run python derive.py pg-jaja
```

Labels: `k3s-token`, `pgbackrest-cipher`, `pg-kine`, `pg-<app>` for every app
in `PG_APPS`. The dev stack uses the fixed seed `cosmos-local-seed`.

## Adding an app database

1. Append the name to `PG_APPS` in `cosmos/derive.py` — the next deploy
   creates the role + database and opens pg_hba for it (pod network only).
2. Derive its password (label `pg-<name>`) and seal it into the app's
   SealedSecret. In-cluster DB address is always `10.42.0.1:5432`.

## Rebuild semantics ("nuclear rebuild" = resume)

The server is rebuilt **in place** (Hetzner's rebuild action, `rebuild.py`): it
keeps its id, IPs, type and the attached volume and only gets a fresh root
disk, so a rebuild never depends on Hetzner having a free `cx33`. The script
stops k3s and its pods → backups → Postgres, unmounts `/data`, rebuilds, then
waits for cloud-init to finish without errors and for the k3s node. The fresh disk remounts `/data`, reinstalls PG
(same pinned major, latest minor), finds the existing data dir, and k3s
re-adopts the existing datastore via the derived token — the *same* cluster
resumes: same CA, same Secrets, same PVs.

Two ways to trigger it:

- **CI, when cloud-init changes.** `pulumi up` rebuilds only if the rendered
  cloud-init or the image changed. Any other push leaves the server alone.
  `GH_PAT` is left out of that comparison, so rotating the token does not
  rebuild anything by itself.
- **By hand, when nothing changed** (or when the server cannot be stopped
  cleanly):
  ```bash
  ./force-rebuild.sh
  ```
  Needs the full prod environment in `.envrc`: `HCLOUD_TOKEN`, `ARIES`,
  `ARIES_PUB`, `GH_PAT`, `PULUMI_ACCESS_TOKEN`, `PULUMI_CONFIG_PASSPHRASE`.
  The server boots with the `GH_PAT` of whoever ran the rebuild.

A failed run is safe to repeat: a server that already booted from the wanted
cloud-init and image is only verified, not rebuilt again (unless forced). If
the run failed after stopping services, prod stays down until the next run.

Still a real replace (new server, needs capacity): changing `location` or the
`ARIES` ssh key. Check the PR preview for `replace` on the server before
merging.

- Never skip more than one Kubernetes minor between rebuilds.
- After an Ubuntu major bump nothing special is needed (initdb used the
  builtin locale provider, so glibc collation changes can't corrupt indexes).

## Restore

All commands as root on the server. `pg-restore.sh` refuses to run without
`--yes-destroy-data`.

**In-place (bad data / corruption), latest backup:**
```bash
/opt/cosmos/pg-restore.sh --yes-destroy-data
```

**Point-in-time:**
```bash
/opt/cosmos/pg-restore.sh --yes-destroy-data --type=time "--target=2026-08-02 10:00:00+00" --target-action=promote
```

**Full loss (server AND volume gone):**
1. `uv run pulumi up` (CI, or locally with the full `.envrc`) — fresh server
   and volume, fresh (empty) PG, cluster boots new. The server boots straight
   from the current cloud-init, so `rebuild-server` only verifies it.
2. `/opt/cosmos/pg-restore.sh --yes-destroy-data` — pulls the repo state back
   (prod: object storage; dev: the backup disk); k3s restarts against the
   restored datastore.
3. Verify (below). ArgoCD self-heal converges anything newer than the backup.

**Verify after any restore:** node `Ready`; all Applications Synced/Healthy;
sealed secrets decrypting (`kubectl get sealedsecrets -A`); `sudo -u postgres
pgbackrest --stanza=cosmos info` shows the expected backups; a WAL archive is
advancing (`select * from pg_stat_archiver`).

## PostgreSQL major upgrade

DBs are megabytes — dump/restore beats `pg_upgrade` surgery here. Rehearse on
the local `dev` twin first. `cosmos/pg-major-upgrade.sh` lives in git (not in
cloud-init, to stay under Hetzner's 32 KiB `user_data` limit) and is piped over
SSH:

1. **Quiesce and dump on the old server** (before merging the bump, since CI
   auto-deploys on push to `main`):
   ```bash
   ssh root@<host> bash -s -- --dump < cosmos/pg-major-upgrade.sh
   ```
2. Bump `{% set pg_major = NN %}` in `cosmos/cloud-init.yaml.j2` (and
   `jaja/docker-compose.local.yml` to keep local dev aligned).
3. Deploy. The `pg-bootstrap.sh` tripwire sees `/data/postgres/<old>/main` and
   **halts cloud-init** before `pgBackRest` or `k3s` run — this is expected,
   and so is `rebuild-server` failing in CI.
4. Run the upgrade script over SSH (parks `<old>` → `<old>.pre-upgrade`,
   `initdb`s the new major, restores the dump with `archive_mode=off`, verifies
   all DBs, upgrades the `pgBackRest` stanza offline, re-syncs passwords via
   `pg-bootstrap.sh`, checks archiving, and takes a fresh full backup):
   ```bash
   ssh root@<host> bash -s -- --yes-upgrade-from <old> < cosmos/pg-major-upgrade.sh
   ```
5. Finish booting cleanly so `k3s` installs and `cloud-init status` clears:
   ```bash
   ssh root@<host> 'cloud-init clean --logs && reboot'
   ```
6. Re-run the deploy: `rebuild-server` sees the server already on the new
   cloud-init, verifies clean `cloud-init` + `k3s` node `Ready`, and goes green.
7. Verify (same checks as Restore above), immediately remove the plaintext dump
   (`shred -u /data/pg_dumpall.sql`), and delete `/data/postgres/<old>.pre-upgrade`
   after a 24–48h soak.

*Rollback before `stanza-upgrade`:* `rm -rf /data/postgres/<new> && mv /data/postgres/<old>.pre-upgrade /data/postgres/<old>`, revert `pg_major` → redeploy (S3 stanza untouched).

## Drills (do these, they're the whole point)

| Drill | Where | Cadence |
|---|---|---|
| Rebuild-resume (`pulumi destroy` VM, keep data disk → `up`) | local twin | after any cloud-init change |
| In-place restore | local twin | monthly-ish |
| Full-loss restore (VM + data disk wiped) | local twin | quarterly-ish |
| Rebuild-resume (`./force-rebuild.sh`, keep volume) | prod | on a cadence, by hand |

## Rotation

Rotate the seed = new seed in config + rebuild (bootstrap `ALTER ROLE`s new
passwords, k3s token changes → datastore bootstrap re-keys) + re-seal every
app SealedSecret that embeds a derived password + `stanza-create` against a
fresh repo path (old backups stay readable with the old cipher pass only).
Rotate S3 keys freely — config change + rebuild, nothing else depends on them.
Rotate `GH_PAT` = new token in the CI secret and `.envrc`, then
`./force-rebuild.sh` (or wait for the next cloud-init change): the token is
kept out of the rebuild trigger on purpose.
