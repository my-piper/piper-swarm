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

`promtail` runs on every node and sends the logs of every Piper service
(backend, the workers, periodic, sockets, oauth, metrics, registry, mcp and
deno) to `CLIENT_URL` in `config/promtail/config.env`, the log store's Loki
push URL; `make up` stops while it is the template's placeholder. Each line
carries `job="piper"`, `service` (the swarm service without the stack prefix,
e.g. `process_rapid_nodes`), `container`, `level` and `logger` (the backend
module), plus `env` and `project`; the launch and node ids stay in the JSON
line. In Grafana's `victoriametrics-logs`: `job:piper service:run_launches
"<launch id>"`. It ships the containers with the label `logs=piper`: every
service built on `x-piper` has it, and deno sets it itself; a new service that
is not built on `x-piper` needs it too. Retention is the log store's own
setting.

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
