# DevOps

## Setup

### SeaweedFS

from `weed shell` execute:

```shell
fs.configure -locationPrefix=/buckets/artefacts/ -ttl=2w -volumeGrowthCount=1 -replication=000 -apply
fs.configure -locationPrefix=/buckets/assets/ -ttl=6M -volumeGrowthCount=1 -replication=000 -apply
fs.configure -locationPrefix=/buckets/outputs/ -ttl=2w -volumeGrowthCount=1 -replication=000 -apply

s3.configure -user=anonymous -actions=Read:artefacts,Read:outputs,Read:assets -apply
s3.configure -access_key=${S3_ACCESS_KEY} -secret_key=${S3_SECRET_KEY} -user=piper -actions=Read:artefacts,Write:artefacts,Read:outputs,Write:outputs,Read:assets,Write:assets,Read:registry,Write:registry -apply

s3.configure -access_key=4f892d9edc9331b338f7b0ac204c6e88 -secret_key=f9fd903b3a26ee66222d3794eb2a4827 -user=piper -actions=Read:artefacts,Write:artefacts,Read:outputs,Write:outputs,Read:assets,Write:assets,Read:registry,Write:registry -apply

s3.configure -user=piper -delete -apply
```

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
make up
make status
```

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

### Resources

Every service sets a memory limit and reservation in `deploy.resources`.

- **Reservation** = the task's usual use (about p95). Swarm only uses it to
  place tasks; it sets nothing aside. Sum per node stays well inside RAM minus
  what the host keeps (4 GiB on piper-2/3, 16 GiB on piper-1 for page cache), and
  piper-2 or piper-3 alone must hold every Piper worker, backend and deno task.
- **Limit** = about 1.5x the highest use seen, at least 2x current use. It stops
  one runaway task from taking the node down; limits may add up to more than RAM.
- **Node.js heap**: `NODE_OPTIONS=--max-old-space-size` at about 65% of the limit
  (`x-piper` 320 for 512m, `x-worker` 512 for 768m), so a leak restarts the task
  before the cgroup OOM-kills it. Change both together.
- **Internal caches** fit inside their limit: ClickHouse
  (`config/clickhouse/config.d/memory.xml`), Kafka `KAFKA_HEAP_OPTS`, Mongo
  `--wiredTigerCacheSizeGB`, Redis `maxmemory` (`noeviction`, BullMQ needs it).
- **CPU**: small reservations only, no CPU limits (throttling stalls Node's event
  loop and the databases).

Check usage with `docker stats --no-stream` before changing a value.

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
docker node update --label-add clickhouse=true art-piper-1
docker node update --label-add imgproxy=true art-piper-1
docker node update --label-add kafka=true art-piper-1
docker node update --label-add mongo=true art-piper-1
docker node update --label-add piper-worker=true art-piper-2
docker node update --label-add piper-backend=true art-piper-1
docker node update --label-add piper-sockets=true art-piper-1
docker node update --label-add piper-periodic=true art-piper-2
docker node update --label-add piper-oauth=true art-piper-1
docker node update --label-add redis=true art-piper-1
docker node update --label-add seaweedfs=true art-piper-1
docker node update --label-add seaweedfs-filer=true art-piper-1
```

## Monitoring

`vmagent` scrapes every service on the `monitoring` network that has
`prometheus-job` and `prometheus-port` deploy labels. The `deno` service is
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


CREATE USER piper IDENTIFIED BY 'llOQwFzqAE2Z0de0';
GRANT ALL ON piper.* TO piper;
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
