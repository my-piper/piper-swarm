# DevOps

## Setup

### SeaweedFS

from `weed shell` execute:

```shell
s3.bucket.create -name failed

fs.configure -locationPrefix=/buckets/artefacts/ -ttl=2w -volumeGrowthCount=1 -replication=000 -apply
fs.configure -locationPrefix=/buckets/assets/ -ttl=6M -volumeGrowthCount=1 -replication=000 -apply
fs.configure -locationPrefix=/buckets/outputs/ -ttl=2w -volumeGrowthCount=1 -replication=000 -apply
fs.configure -locationPrefix=/buckets/failed/ -ttl=4w -volumeGrowthCount=1 -replication=000 -apply

s3.configure -user=anonymous -actions=Read:artefacts,Read:outputs,Read:assets,Read:failed -apply
s3.configure -access_key=${S3_ACCESS_KEY} -secret_key=${S3_SECRET_KEY} -user=piper -actions=Read:artefacts,Write:artefacts,Read:outputs,Write:outputs,Read:assets,Write:assets,Read:registry,Write:registry,Read:failed,Write:failed -apply

s3.configure -user=piper -delete -apply
```

Piper copies the files of failed Launches to the `failed` bucket when
`FAILED_BUCKET_NAME=failed` is set in `piper.env`. Create the bucket and its
access rules first, and keep its `ttl` longer than that of `artefacts` and
`outputs`.

Run only one `seaweedfs-filer`, and keep its update order `stop-first`. Two
filers that share the name `seaweedfs-filer` leave one without new volume
locations as soon as the other stops: S3 copies then answer 500 with
`no location found for volume`, and the master and that filer use a full CPU
core or more. To recover, run
`docker service update --force piper_seaweedfs-filer`.

## Load configs

```shell
mkdir /opt/piper
mkdir /opt/piper/devops
cd /opt/piper
git config --global credential.helper store
git clone https://gitlab.com/generative-core/piper/devops/platform.git ./devops
```

## Run system

```bash
make install   # first deploy of a new environment: starts the databases first
make up        # every later deploy
make status
```

### Deploying a new image

Set `PIPER_IMAGE_TAG` in `config/swarm.env` and run `make up`. Before it rolls
the services, `make up` runs `make migrate` (`deploy/migrate.sh`):

1. It checks that `mongo`, `redis`, `clickhouse` and `kafka` are running and
   stops if one is not. It never creates or updates them, so changes to their
   own files are applied by the main deploy, after the migrations.
2. It runs `components/jobs/mongo-init-job.yaml`, then
   `clickhouse-init-job.yaml`, each in a short-lived stack
   `${SWARM_STACK_NAME}-migrate` on the main stack's `database` network. It
   prints each job's log and removes the stack afterwards.
3. When a job fails, or does not finish within `MIGRATE_TIMEOUT` seconds
   (default 1800), it stops with an error and the services stay on their
   current image.

Migrations that are already applied are skipped, so a deploy with nothing
pending only spends the time to start the two jobs. `make migrate` also runs on
its own. Take a backup first (`make backup-mongo`, `make backup-clickhouse`)
when the image ships migrations that rewrite or delete data.

**Rolling back** to an older image: run `make up SKIP_MIGRATE=1`. The older
image's migrations end below the database's version, so its `migrate up` fails.
Migrations stay applied; they must remain compatible with the previous image.

### When a migration fails

A failed migration leaves golang-migrate's `schema_migrations` marked dirty at
that version, and every later run fails with `Dirty database version N` until
it is cleared:

1. Read the job's log that `make migrate` printed: it names the version and the
   error.
2. Fix the cause. A migration file is not applied atomically: undo the part of
   migration N that ran, or finish it by hand.
3. Mark the version clean: `force N-1` to run N again, or `force N` if you
   finished it by hand. For Mongo:

   ```shell
   docker service create --name piper-migrate-force --mode replicated-job \
     --restart-condition none --with-registry-auth \
     --network ${SWARM_STACK_NAME}_database --env-file config/piper/piper.env \
     --entrypoint bash ghcr.io/my-piper/piper:${PIPER_IMAGE_TAG} \
     -c 'migrate -path=../migrations/mongo -database="$MONGO_URL/$MONGO_DB" force <N>'
   docker service logs piper-migrate-force
   docker service rm piper-migrate-force
   ```

   For ClickHouse, use `-path=../migrations/clickhouse` and the database URL
   that `backend/packages/migrations/clickhouse-database.ts` in the piper repo
   builds.
4. Run `make up` again.

### Content Security Policy

The backend's Traefik middleware sets the CSP. Its default permits Monaco's
`blob:` workers (`worker-src 'self' blob:`) and embedded font
(`font-src 'self' https://fonts.gstatic.com data:`), without allowing `blob:`
or `data:` in `script-src`.

`PIPER_CSP` in `config/swarm.env` overrides the entire default policy. For an
existing deployment with a custom policy, add `worker-src 'self' blob:` and add
`data:` to its existing `font-src` directive (do not duplicate directives).
Run `make up` to apply the policy, then reload the editor and check the page's
`Content-Security-Policy` response header and browser console.

### Piper rolling deployments

`components/piper.yaml` uses one-at-a-time, start-first updates and rollbacks.
Failed updates automatically roll back, with a 90-second failure-monitoring
window per task. Containers get up to 60 seconds to shut down after SIGTERM.

The backend defaults to two replicas (`BACKEND_REPLICAS` overrides this). Its
`/health` check gates Swarm readiness, and Traefik also probes `/health` before
keeping a backend in rotation. The endpoint must report success only when the
application is ready to serve requests. The 60-second health-check start period
allows startup failures; a successful check can mark the container ready sooner.

For deployment without interrupted requests:

- Keep `BACKEND_REPLICAS` at least 2 and reserve capacity on eligible nodes for
  one extra task per service during updates. Multiple services may update at once.
- The application must handle SIGTERM, drain in-flight requests and finish active
  jobs within the grace period. A grace period alone does not implement draining.
  Routing removal must also be coordinated with Traefik's service discovery.
- Keep database migrations and shared state compatible with both image versions
  while old and new tasks overlap.
- OAuth, sockets, workers and other Piper services have no readiness probes
  configured here. Add application-specific probes before treating their
  start-first updates as readiness-gated. Worker and periodic tasks must tolerate
  overlapping instances without processing jobs twice.
- Existing WebSocket connections cannot transfer between containers. Clients
  must reconnect when their container stops; scaling sockets additionally
  requires compatible session routing and shared state.

These settings improve rolling-update availability, but do not guarantee
zero downtime for the entire stack or protect against node/proxy failures.
Validate a deployment under continuous HTTP traffic and active jobs/connections
in staging before relying on it in production.

### Updating the SeaweedFS filer config

Edit `config/seaweedfs/filer.toml`, then run `make up`. The deployment uses
`sha256sum` to include a content hash in the stack-scoped Swarm config name.
Changed content creates a new config and updates the filer service; unchanged
content reuses the existing config. The filer restarts when its config changes.

Old configs are retained for rollback. Remove obsolete versions with
`docker config rm <config-name>` only after they are no longer needed or in use.
When deploying directly with `docker stack deploy`, export
`SEAWEEDFS_FILER_CONFIG_HASH` as the first 16 characters of the file's SHA-256
hash and set `SWARM_STACK_NAME` to the stack being deployed.

## Docker

```shell
docker node update --label-add clickhouse=true piper-1
docker node update --label-add imgproxy=true piper-1
docker node update --label-add kafka=true piper-1
docker node update --label-add mongo=true piper-1
docker node update --label-add piper-worker=true piper-2
docker node update --label-add piper-worker=true piper-3
docker node update --label-add piper-backend=true piper-1
docker node update --label-add piper-backend=true piper-3
docker node update --label-add piper-sockets=true piper-1
docker node update --label-add piper-sockets=true piper-3
docker node update --label-add piper-periodic=true piper-2
docker node update --label-add piper-periodic=true piper-3
docker node update --label-add piper-oauth=true piper-1
docker node update --label-add redis=true piper-1
docker node update --label-add seaweedfs=true piper-1
docker node update --label-add seaweedfs-filer=true piper-1
```

## Monitoring

`vmagent` scrapes every service on the `monitoring` network that has
`prometheus-job` and `prometheus-port` deploy labels, on `/metrics` unless a
`prometheus-path` label names another path. Redpanda is scraped as
`job="redpanda"` on port `9644` (`/public_metrics`); its Grafana dashboard is
`grafana/redpanda-ops.json`, generated with `rpk generate grafana-dashboard
--dashboard operations` and filtered by the `project` label. The `deno` service is
scraped as `job="deno"` on port `9464` (`/metrics`); its Grafana dashboard is
`grafana/piper-deno.json` in the
[piper-deno](https://github.com/my-piper/piper-deno) repository.

## Clickhouse

```sql
CREATE USER admin IDENTIFIED BY '';
GRANT ALL ON *.* TO admin WITH GRANT OPTION;

CREATE USER grafana IDENTIFIED BY '<>';
GRANT SELECT ON piper.* TO grafana;
GRANT SELECT ON system.* TO grafana;
GRANT dictGet ON piper.* TO grafana;


CREATE USER piper IDENTIFIED BY '<>';
GRANT ALL ON piper.* TO piper;
GRANT TABLE ENGINE ON KAFKA TO piper;

CREATE USER backup IDENTIFIED BY '<>';
GRANT BACKUP ON piper.* TO backup;
GRANT WRITE ON DISK TO backup;
```

## MCP server

The `mcp` service is Piper's MCP server for AI agents (piper ADR 0015,
`docs/backend-http-contracts.md`). Traefik routes only `/mcp` and `/mcp/...` on
`${DOMAIN}` to it, on port `8087`. Its `/livez`, `/readyz`, `/health` and
`/metrics` are not routed: Swarm checks `/livez` on the task, Traefik checks
`/readyz` and vmagent scrapes `/metrics` as `job="mcp"`. It runs on the
`piper-backend` nodes, and `MCP_REPLICAS` (default 1) sets how many tasks run.

Agents connect with a user's API token:

```shell
claude mcp add --transport http piper https://${DOMAIN}/mcp --header "Authorization: Bearer <api token>"
```

Optional settings in `config/piper.env`: `MCP_CALL_TIMEOUT` (ms a call waits
for its launch, default 300000), `MCP_POLL_INTERVAL` (default 1000) and
`MCP_MAX_BLOCKED` (calls one task lets wait at once, default 100; `0` never
waits). `stop_grace_period` is 40 s, so calls still waiting get the 30 s
shutdown grace to answer.
