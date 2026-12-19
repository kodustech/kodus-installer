# Kodus on Docker Compose

The fastest way to self-host [Kodus](https://github.com/kodustech/kodus-ai) — the
AI code reviewer whose agent Kody reviews your pull requests — on a single VM or
host. For clusters, use the [Helm charts](../charts/README.md) instead. New here?
Read the [root README](../readme.md) first for what Kodus is and how it works.

This guide is the in-repo companion to the hosted walkthrough at
[docs.kodus.io](https://docs.kodus.io/how_to_deploy/en/deploy_kodus/generic_vm).

## Requirements

- **Docker** and **Docker Compose** (v2 `docker compose` or legacy `docker-compose`)
- **Git**
- A host reachable by your Git provider **for webhooks** (a public hostname, or a
  tunnel like ngrok/cloudflared for local testing)
- An **LLM API key** (OpenAI or Anthropic) — reviews don't run without one

## Quick start

```bash
# 1. Get the config template and mint secrets
cp .env.example .env
./scripts/generate-secrets.sh        # fills JWT/crypto/etc. secrets in .env

# 2. Edit .env — set the required values (see Configuration below)

# 3. Validate, then install
./scripts/validate-env.sh            # checks required vars & types against the schema
./scripts/install.sh                 # starts the stack, waits for health
```

`install.sh` refuses to start until the required variables are set and the webhook
URLs are well-formed, so fix anything it reports before re-running. When it
finishes, open **http://localhost:${WEB_PORT:-3000}**.

> Migrations and seeds run **automatically** when the `api` container starts — there
> is no separate migration step.

### Guided install with Claude Code

Prefer an interactive install that walks every option, generates secrets, and
verifies the result? See the [root README](../readme.md) (Quick start → Option A).

## Configuration

Required values live in `.env`. The authoritative required-list is generated from
kodus-ai's schema (`scripts/schema-vars.sh`) and enforced by both `validate-env.sh`
and `install.sh`. The ones you'll always set:

| Variable | What it is |
|----------|------------|
| `WEB_HOSTNAME_API` | Hostname **only** (no scheme/path) the web uses to reach the API. Required once webhooks are configured. |
| `NEXTAUTH_URL` | Full URL of the web UI (`https://…` in production). Used for sign-in/OAuth callbacks. |
| `API_<provider>_CODE_MANAGEMENT_WEBHOOK` | Public `https://` URL the Git provider calls, e.g. `https://<host>/github/webhook`. **At least one is required** (GitHub, GitLab, Bitbucket, Azure Repos, Forgejo). |
| `API_RABBITMQ_ENABLED` | Must be `true` — RabbitMQ is required. |
| Secrets (JWT, crypto, …) | Minted by `./scripts/generate-secrets.sh`; never hand-write them. |

**LLM key (for reviews).** Kodus is bring-your-own-key. Set `API_OPEN_AI_API_KEY`
in `.env` **or** add it later in the UI (**Settings → BYOK**). Anthropic/Claude
keys go in the **same** `API_OPEN_AI_API_KEY` slot — Kodus picks the SDK from the
model id. Not required to boot, but no reviews run without it.

**Version pinning.** `IMAGE_TAG` selects the Kodus version for every app image
(defaults to `latest` — pin a real tag like `2.2.15` in production).

**MongoDB observability.** Docker Compose installations default
`OBSERVABILITY_MONGO_ENABLED` to `false` because the exporter persists logs and
telemetry in MongoDB. Set it to `true` explicitly only when you intend to retain
and monitor that data. Disabling the exporter does not disable Kodus' primary
MongoDB connection.

### Optional services

- **MCP manager** — set `API_MCP_SERVER_ENABLED=true` and `install.sh` starts the
  `kodus-mcp-manager` container (it provisions Model Context Protocol servers per
  organization). Requires `API_KODUS_SERVICE_MCP_MANAGER` and
  `API_KODUS_MCP_SERVER_URL`.
- **Analytics worker** — behind the `analytics` Compose profile. Start it after
  the stack is up; `--no-deps` keeps Compose from starting the bundled databases
  and RabbitMQ on an install that uses external ones:
  ```bash
  docker compose --profile analytics up -d --no-deps worker-analytics
  ```
- **Deep scan worker** (alpha) — behind the `security-scan` Compose profile, and
  needs `ALPHA_FEATURES=true` in `.env`. Start it with:
  ```bash
  docker compose --profile security-scan up -d --no-deps worker-security-scan
  ```
- **PgBouncer** — behind the `pgbouncer` Compose profile, in transaction mode,
  in front of the bundled Postgres. See
  [PostgreSQL behind a pooler](#postgresql-behind-a-pooler-or-an-ha-cluster).

## Your first review

Once the stack is healthy:

1. Open **http://localhost:${WEB_PORT:-3000}** and create an account.
2. Ensure an **LLM key** is set (`.env` or **Settings → BYOK**).
3. Under **Git Settings**, connect a repository — Kodus registers the webhook on
   the provider using the `API_<provider>_CODE_MANAGEMENT_WEBHOOK` URL, which must
   be reachable from the internet.
4. Open a pull request. Kody reviews it automatically, or comment
   `@kody start-review`.

See the [root README](../readme.md#your-first-review) for the same flow condensed.

## External databases or RabbitMQ

Already run PostgreSQL (with pgvector), MongoDB, or RabbitMQ? Point Kodus at them
and skip the local containers:

```bash
USE_LOCAL_DB=false
USE_LOCAL_RABBITMQ=false

API_PG_DB_HOST=your-postgres-host      # needs the pgvector extension
API_PG_DB_PORT=5432
API_MG_DB_HOST=your-mongodb-host
API_MG_DB_PORT=27017

API_RABBITMQ_URI=amqp://user:pass@your-rabbitmq-host:5672/kodus-ai
```

With `false`, `install.sh` doesn't start (or health-check) the corresponding local
service. The RabbitMQ vhost must be `kodus-ai`, and the URI credentials must match
`RABBITMQ_DEFAULT_USER` / `RABBITMQ_DEFAULT_PASS` when using the bundled broker.

### PostgreSQL behind a pooler or an HA cluster

Kodus works behind PgBouncer in session or transaction mode. Give it two
endpoints: the pooler for queries, and PostgreSQL itself (the current primary)
for migrations and the LISTEN connection that carries live events between api
and worker. Neither works through a transaction-mode pooler.

It needs Kodus 2.2.13 or later in `IMAGE_TAG`: 2.2.12 and earlier
ignore the direct connection, so migrations, LISTEN and locks would go through
the pooler. Setting the direct connection also moves Kodus's locks from session
locks to rows, which containers still on the old settings do not see: run
`docker compose down` before starting with the new `.env`.

```bash
API_PG_DB_HOST=your-pgbouncer-host
API_PG_DB_PORT=6432
API_PG_DB_DIRECT_HOST=your-postgres-primary   # not the pooler
API_PG_DB_DIRECT_PORT=5432
```

PgBouncer must track the two timeouts Kodus sets when it connects, or it
refuses every connection with `unsupported startup parameter: statement_timeout`:

```ini
track_extra_parameters = statement_timeout,idle_in_transaction_session_timeout
```

For an HA cluster, point both hosts at endpoints that always reach the primary
(a VIP, HAProxy with Patroni health checks). Kodus takes one host per
connection and does not use read replicas.

To try it with the bundled Postgres, start the `pgbouncer` profile and set
`API_PG_DB_HOST=db_kodus_pgbouncer`, `API_PG_DB_PORT=5432` and
`API_PG_DB_DIRECT_HOST=db_kodus_postgres`:

```bash
COMPOSE_PROFILES=pgbouncer docker compose up -d
```

`./scripts/doctor.sh` reports the result under `database.locks` and
`database.listen`. Full reference:
[PostgreSQL behind a connection pooler](https://docs.kodus.io/how_to_deploy/en/deploy_kodus/postgres_pooler).

## Updating to a new version

```bash
# 1. Pin the new version
#    edit .env → IMAGE_TAG=<new-tag>

# 2. Pull and recreate (migrations run on api startup)
docker compose pull
./scripts/install.sh          # or: docker compose up -d --force-recreate
```

Pull the latest installer too (`git pull`) so `docker-compose.yml`,
`scripts/schema-vars.sh`, and `.env.example` stay in sync with the release.

With the Kody Runtime installed, `sudo ./scripts/install.sh` keeps its env on the API
and the worker (its `runtime/state` is root's); upgrade the Runtime itself with `sudo scripts/runtime/upgrade.sh`
([docs/runtime.md](runtime.md#upgrade)).

## Data & backups

Persistent data lives in named Docker volumes — back these up:

| Volume | Contents |
|--------|----------|
| `pgdata` | PostgreSQL (primary data) |
| `mongodbdata` | MongoDB |
| `rabbitmq-data-prod` | RabbitMQ state |
| `log_volume` | Service logs |

`docker compose down` stops the stack **without** deleting these volumes; add `-v`
only when you intend to wipe all data.

The Kody Runtime keeps its own databases (`kodus_runtime`, `kodus_openbao`) in
`pgdata`, its generated secrets in `runtime/state/`, and OpenBao's unseal key
apart from both: back them up with `sudo scripts/runtime/backup.sh`
([docs/runtime.md](runtime.md#backup-and-restore)).

## Verify the deployment

```bash
./scripts/doctor.sh            # are reviews running? then every problem, worst first
./scripts/doctor.sh --verbose  # also every passing check and the full log
./scripts/validate-env.sh      # .env vs schema; diffs against what containers loaded
```

`doctor.sh` is the first thing to run when something looks off. Its first line
is the verdict (`Reviews: NOT RUNNING`, `COULD NOT VERIFY`, `RUNNING, DEGRADED` or
`OK`), followed by each problem with what you lose and the one thing to do:

- ✘ reviews do not run, ! reviews run degraded, ? could not verify,
  i optional feature off, - skipped on purpose by your settings.
- `COULD NOT VERIFY` means nothing is known to be broken, but the review checks
  inside the api did not answer (or the api could not tell), so the run cannot
  say reviews are fine.

It exits 1 for `NOT RUNNING`, 2 for `COULD NOT VERIFY` and 0 otherwise, and it
can be run from any directory.

Besides the containers and config, it asks the api to check what only the app
can see: the worker taking jobs, a real call to your model, the Git token and
webhook on every selected repository, seats, the code graph. It changes nothing
and prints no secret, so the output can be pasted into a support thread.

When support asks for more, build a support bundle:

```bash
./scripts/collect-diagnostics-compose.sh   # prints the path of kodus-diagnostics-compose-<stamp>.tar.gz
```

It is read-only and holds the host and Docker versions, each container's image,
state and restarts, recent Docker events, the last 500 log lines
of every service, `.env` key names (never values), `validate-env.sh` and RabbitMQ
status, and the doctor's output. Every file goes through a redactor that removes
credentials in URLs, tokens, keys and any secret value from your `.env`; still,
look inside before you share it.

## Ports

| Port | Service |
|------|---------|
| 3000 | web UI |
| 3001 | api |
| 3101 | mcp-manager (when enabled) |
| 3332 | webhooks |
| 5432 | PostgreSQL |
| 27017 | MongoDB |
| 5672 | RabbitMQ (AMQP) |
| 15672 | RabbitMQ management UI |
| 15692 | RabbitMQ Prometheus metrics |

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| `install.sh` reports missing/invalid vars | Set them in `.env`; re-run `validate-env.sh` |
| Docker daemon not running | `docker info` |
| Port already in use | Free the port or remap it in `.env` (see the table above) |
| RabbitMQ connection errors | `API_RABBITMQ_URI` must match user/pass and use vhost `kodus-ai` |
| Doctor: "The message queue is blocking new jobs" (`Error publishing message to RabbitMQ … timeout` in the logs) | A RabbitMQ resource alarm. The bundled broker stops taking jobs while free disk is below 1.2× the machine's RAM, or while it holds more than 40% of it: free disk space (or add RAM) and it resumes by itself |
| DB errors | Check Postgres/Mongo credentials; Postgres needs the pgvector extension |
| Service crash / boot loop | `docker compose logs -f api` (or `worker`, `webhooks`, `rabbitmq`) |
| MongoDB exits with `SERVER-121912` | MongoDB 8.3 does not start on Linux kernels 6.19+. `install.sh` handles this by writing `KODUS_MONGO_IMAGE=docker.io/mongo:8.2.11` to `.env`; if you upgrade with `docker compose` directly, add that line yourself |
| **Reviews never trigger** | No LLM key set, or the webhook URL isn't reachable from your Git provider — see [Your first review](#your-first-review) |

## Security notes

- Secrets are generated into `.env` (and read as env vars) — keep `.env` out of
  version control (`.gitignore` already excludes it).
- Databases and RabbitMQ are only published on the host for convenience; in
  production, restrict those ports with a firewall or remove the host port
  mappings and reach them over the internal Compose networks only.
- Pin `IMAGE_TAG` to a real release (never `latest`) for reproducible deploys.
- For encryption in transit/at rest, air-gapped setups, and SOC 2-oriented
  hardening, the [Helm deployment](../charts/README.md) has dedicated guidance.

## Related docs

Official docs at [docs.kodus.io](https://docs.kodus.io) go deeper on:

- [Architecture](https://docs.kodus.io/how_to_deploy/en/kodus_architecture) — services, networks, data flow
- [Production install (VM)](https://docs.kodus.io/how_to_deploy/en/deploy_kodus/generic_vm) · [Updating](https://docs.kodus.io/how_to_deploy/en/deploy_kodus/updating) · [Reverse proxy](https://docs.kodus.io/how_to_deploy/en/deploy_kodus/reverse_proxy) · [Troubleshooting](https://docs.kodus.io/how_to_deploy/en/deploy_kodus/troubleshooting)
- [MCP manager](https://docs.kodus.io/how_to_deploy/en/deploy_kodus/mcp_manager) · [Analytics worker](https://docs.kodus.io/how_to_deploy/en/deploy_kodus/analytics_worker)
- Git provider webhooks: [GitHub](https://docs.kodus.io/how_to_deploy/en/platforms/github/github_webhook) · [GitLab](https://docs.kodus.io/how_to_deploy/en/platforms/gitlab/gitlab_webhook) · [Bitbucket](https://docs.kodus.io/how_to_deploy/en/platforms/bitbucket/bitbucket_webhook) · [Azure DevOps](https://docs.kodus.io/how_to_deploy/en/platforms/azure_devops/azdevops_webhook) · [Forgejo](https://docs.kodus.io/how_to_deploy/en/platforms/forgejo/forgejo_webhook)
- [BYOK / LLM keys](https://docs.kodus.io/how_to_use/en/byok)

---

Deploying to Kubernetes or OpenShift instead? See [charts/README.md](../charts/README.md).
