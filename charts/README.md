# Kodus on Kubernetes & OpenShift (Helm)

[Kodus](https://github.com/kodustech/kodus-ai) is a **self-hosted AI code reviewer**
— its agent Kody reviews your pull requests in your own infrastructure. These Helm
charts deploy the full stack on Kubernetes or OpenShift, alongside the Docker
Compose option in the [repo root](../readme.md). New here? Start with the root
README, then come back for the cluster deployment.

**See also:** [Architecture](https://docs.kodus.io/how_to_deploy/en/kodus_architecture)
· [BYOK / LLM keys](https://docs.kodus.io/how_to_use/en/byok)
· [full docs](https://docs.kodus.io) ([llms.txt](https://docs.kodus.io/llms.txt)).

- `kodus/` — the deployable chart (Kubernetes **and** OpenShift, via `platform`).
- `kodus-common/` — a Helm *library* chart (shared helpers/templates). Not
  installed directly.

## Requirements

- Helm 3.8+
- Kubernetes 1.28+ or OpenShift 4.14+
- For `mode: operator` data stores, the matching operator pre-installed
  (see [Data stores](#data-stores)).

## Quick start (Kubernetes, bundled data stores)

The default `bundled` mode brings up PostgreSQL (pgvector), MongoDB and RabbitMQ
as StatefulSets this chart manages — the equivalent of docker-compose
`USE_LOCAL_DB=true`. One command, no operators:

```bash
helm install kodus oci://ghcr.io/kodustech/charts/kodus --version 0.4.3 \
  -n kodus --create-namespace \
  --set global.config.WEB_HOSTNAME_API=api.kodus.example.com \
  --set global.config.NEXTAUTH_URL=https://kodus.example.com \
  --set ingress.hosts.web.host=kodus.example.com \
  --set ingress.hosts.api.host=api.kodus.example.com
```

No clone, no `helm dependency build`. Pinning `--version` is what makes
`helm rollback` and `helm upgrade` mean something later, and what lets Argo CD or
Flux track this chart at all.

**Verify it before you install it** — the chart decides which images run, under
which `securityContext`, holding which RBAC. See
[verifying what you're about to install](#verifying-what-youre-about-to-install).

Installing from a git checkout still works and is what you want when developing
the chart:

```bash
cd charts/kodus && helm dependency build && helm install kodus . -n kodus --create-namespace
```

Which Kodus release you get is fixed by the chart version: `imageTag` is **pinned**
and matches `Chart.yaml`'s `appVersion`: chart
`0.4.3` installs `2.2.15`. It sets the release for **all** services + migrations at once (like
docker-compose `IMAGE_TAG`); `--set imageTag=` moves the whole stack and
`services.<name>.image.tag` moves one. Auth/crypto secrets are generated
automatically with the correct format and stay stable across upgrades.

It used to default to `latest`, which made sense while the only way to install was
a git checkout. It does not survive a published chart: `helm rollback kodus 0.2.0`
restores values, not image content, so with a floating tag the images re-resolve
to whatever is newest and the rollback silently does nothing. Offering that
command as supported while the tag floats would make it a lie.

Three things `latest` costs, all of which pinning buys back:

| | why |
| --- | --- |
| Consistent version across replicas | `imagePullPolicy: Always` + the HPA (2→4) means a replica added later pulls a **newer** image than its siblings; both then serve traffic behind the same Service. |
| Predictable upgrades | The migration Job is recreated every revision, so a `helm upgrade` intended to change one limit also pulls new app code and runs its schema migrations — and those do not auto-revert. |
| Rollback | `helm rollback` restores values, not image content; `latest` re-resolves to the same new image. |

To run a newer Kodus release than the chart version pins, without waiting for a
chart release: `--set imageTag=<release>`, or `services.<name>.image.digest` to pin by
SHA. `values-dev.yaml` deliberately keeps `latest` — a throwaway trial wants the
newest build, and nothing there is rolled back.

### Choosing / upgrading the Kodus version

```bash
# upgrade to a new release — the migration Job runs first (a normal Job, recreated
# per revision — NOT a Helm hook), then the pods roll
# <release> is a tag from https://github.com/kodustech/kodus-ai/releases (selfhosted-<release>)
helm upgrade kodus . -n kodus --reuse-values --set imageTag=<release>
```

Secrets are preserved across the upgrade (no re-login). Roll back pods with
`helm rollback kodus`, but note DB migrations do not auto-revert — back up the
database before a major upgrade.

### Local / trial

```bash
helm install kodus . -f values.yaml -f values-dev.yaml -n kodus-dev --create-namespace
```

`values-dev.yaml` relaxes the hardening, uses `latest`, single replicas, small
bundled stores.

### Optional services

Both ship **on** so the stack comes up complete. Trim them from a minimal install:

```bash
--set services.mcp-manager.enabled=false       # MCP servers per organization
--set services.worker-analytics.enabled=false  # WORKER_ROLE=analytics ingestion
```

The deep scan worker (alpha) ships **off**. Turn it on with
`--set services.worker-security-scan.enabled=true` and `ALPHA_FEATURES=true`; it
stays out of the HPA at its own `replicas`.

`mcp-manager` needs `API_MCP_MANAGER_REDIRECT_URI` — the public URL the browser is
sent back to after the OAuth dance. The chart derives it from `NEXTAUTH_URL` (or the
web Route/Ingress host) as `<web-url>/setup/mcp/oauth`; set it explicitly when
neither is known at template time.

Both default to `replicas: 1`, so neither gets a PodDisruptionBudget — see
[Availability](#availability-replicas-hpa-and-pdb). Adding your own service under
`.Values.services` is supported, but `postgres`, `mongodb` and `rabbitmq` are
[reserved names](#reserved-service-names).

> **Git webhooks (required to trigger reviews).** Connecting a repo makes Kodus
> register a webhook on the provider using `API_<provider>_CODE_MANAGEMENT_WEBHOOK`.
> If that value is empty the app **silently skips registration** — repos connect
> but reviews never fire. The `kodus-webhooks` server serves `/github/webhook`,
> `/gitlab/webhook`, … at the root (no prefix), so it needs its **own public host**
> (not the api host under a `/webhooks` path).
>
> - **Production:** point `ingress.hosts.webhooks.host` (or `route.hosts.webhooks.host`
>   on OpenShift) at a dedicated public host. The chart then **auto-derives**
>   `API_<provider>_CODE_MANAGEMENT_WEBHOOK = https://<that-host>/<provider>/webhook`
>   — no need to set the env by hand. (Skipped when the host is empty, e.g. an
>   OpenShift router-assigned host unknown at template time, or still the
>   `example.com` placeholder; set the env(s) explicitly then.)
> - **Local testing:** front `kodus-webhooks` with a tunnel (ngrok, cloudflared)
>   and set `API_<provider>_CODE_MANAGEMENT_WEBHOOK` to the tunnel `https://` URL.
>
> `doctor-k8s.sh` flags an empty/`http`/wrong-path webhook value and tells you what
> to set.

## OpenShift

```bash
cd charts/kodus
helm dependency build
helm install kodus . -f values.yaml -f values-openshift.yaml \
  -n kodus --create-namespace \
  --set route.hosts.web.host=kodus.apps.cluster.example.com \
  --set route.hosts.api.host=kodus-api.apps.cluster.example.com \
  --set route.hosts.webhooks.host=kodus-webhooks.apps.cluster.example.com
```

> Note the flat `kodus-api` / `kodus-webhooks` hosts rather than
> `api.kodus.apps…` — see [Route hostnames must be one label
> deep](#route-hostnames-must-be-one-label-deep) below for why the nested form
> breaks TLS.

`values-openshift.yaml` sets `platform: openshift` — Routes replace Ingress, a
SCC path is wired, and pod UIDs are left to the namespace SCC (no hardcoded UIDs,
so `restricted-v2` assigns them). Leave `route.hosts.*.host` empty to let
OpenShift auto-assign the `<name>-<namespace>.apps…` hostname.

Verified on a Red Hat Developer Sandbox (`restricted-v2` SCC): every pod is
admitted under an arbitrary UID, the Routes come up with TLS edge, and the bundled
Postgres (pgvector) and RabbitMQ run fine as that UID.

The things to watch on OpenShift are the **registry** and the **certificate**, not
the SCC.

### Docker Hub mirrors break `mongo:8`

Many enterprise clusters transparently rewrite `docker.io/library/*` to an internal
mirror, so the bundled `mongo:8` fails with `ErrImagePull` — typically
`unauthorized: The client does not have permission for manifest` against a registry
you never configured. The rewrite usually targets **only** `library/*`, which is why
`pgvector/pgvector` and the Kodus images pull fine while Mongo alone fails.

The rewrite may not be visible in the cluster API at all: it can come from
`registries.conf` on the nodes (a MachineConfig) rather than an
`ImageDigestMirrorSet`, so `oc get imagedigestmirrorset` returning nothing does not
mean there is no mirror. Read the actual error on the pod:

```bash
oc describe pod <release>-mongodb-0 -n <ns> | grep -A3 Failed
```

Options:
- override just that image with a public drop-in mirror of the same image —
  `--set mongodb.bundled.image=mirror.gcr.io/library/mongo:8` — or mirror it into
  your own registry and set `global.imageRegistry`;
- or, for production, use `mode: operator` / `external` for the data stores, so the
  images come from a registry you control.

Changing the image on an already-failing StatefulSet does **not** recreate the pod:
the controller waits for the current pod to become Ready, and one stuck in
`ImagePullBackOff` never does. Delete it once after the upgrade —
`oc delete pod <release>-mongodb-0 -n <ns>`.

### Route hostnames must be one label deep

The cluster's default wildcard certificate is issued for `*.apps.<cluster-domain>`,
and **a wildcard matches exactly one DNS label**. So a host like
`api.kodus.apps.example.com` is *not* covered, while `kodus-api.apps.example.com` is.

This fails quietly in the worst way. The app answers normally (`curl -k` returns
200), the Route reports no error, and only TLS-verifying clients reject it — which
includes browsers and, critically, **GitHub/GitLab webhook delivery**. Reviews then
never trigger, with no error surfaced in Kodus.

Prefer flat hostnames under the apps domain:

```bash
--set route.hosts.web.host=kodus.apps.example.com \
--set route.hosts.api.host=kodus-api.apps.example.com \
--set route.hosts.webhooks.host=kodus-webhooks.apps.example.com
```

Verify with certificate validation **on** (no `-k`); exit code 60 means the cert
does not cover the host:

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://kodus-webhooks.apps.example.com/health/ready
```

Use a custom certificate on the Route if you need deeper hostnames.

## Data stores

Each store (`postgres`, `mongodb`, `rabbitmq`) has a `mode`:

| mode | what it does | prerequisite |
|---|---|---|
| `bundled` *(default)* | a StatefulSet run by this chart, using Kodus/official images (pgvector, `kodus-rabbitmq`, mongo) | none |
| `external` | a managed/self-managed service (RDS, Atlas, CloudAMQP, …) | an `existingSecret` with the credentials |
| `operator` | a CR reconciled by a cluster operator (HA) | the operator pre-installed |

> **`bundled` is for dev / trials / evaluation** — single replica, no automated
> backups or failover, and it makes *this chart* responsible for operating a
> database (the subtle bits: Erlang cookie perms, probe tuning, PVC ownership).
> For **production**, use `external` (managed) or `operator` — they hand database
> operation to something purpose-built and remove that whole class of concerns.

Operators for `mode: operator`:

- PostgreSQL → **CloudNativePG** (`postgresql.cnpg.io`). The image **must** ship
  the `vector` extension. The standard `ghcr.io/cloudnative-pg/postgresql:16`
  image does; minimal variants do not. With `networkPolicy.enabled` the chart
  lets the operator reach each instance's status port (8000) from
  `postgres.operator.operatorNamespace` (default `cnpg-system`). Set it to
  where your operator runs: an operator that cannot read instance status
  cannot fail over.
- RabbitMQ → **RabbitMQ Cluster Operator** (`rabbitmq.com`). Uses the pre-built
  `kodus-rabbitmq` image (plugin + vhosts baked in).
- MongoDB → **MongoDB Community Operator** (`mongodbcommunity.mongodb.com`).

### PostgreSQL behind a connection pooler (PgBouncer)

Kodus works behind PgBouncer in session or transaction mode, with two
connections: queries go through the pooler, while migrations and the LISTEN
connection (live events between api and worker) go straight to PostgreSQL —
neither works through a transaction-mode pooler. The chart wires both:

- **`operator` mode** — `postgres.operator.pooler.enabled: true` adds a
  CloudNativePG `Pooler` (PgBouncer, `transaction` by default) in front of
  `<release>-postgres-rw`. The app connects to `<release>-postgres-pooler-rw`;
  migrations and LISTEN keep `<release>-postgres-rw` (`API_PG_DB_DIRECT_HOST`).
  The chart always sets `track_extra_parameters =
  statement_timeout,idle_in_transaction_session_timeout`: Kodus sends both
  when it connects and PgBouncer refuses the connection otherwise.
  ```yaml
  postgres:
    mode: operator
    operator:
      image: <cnpg-image-with-pgvector>
      pooler:
        enabled: true
        parameters:
          max_client_conn: "1000"   # every api/worker/webhooks replica's pool
          default_pool_size: "40"
  ```
- **`external` mode** — point `host`/`port` at your pooler and
  `directHost`/`directPort` (default 5432) at the PostgreSQL primary. Your
  PgBouncer needs the same `track_extra_parameters` line. When the pooler
  exposes the database under another name or user, or TLS differs between
  the pooler and PostgreSQL, put a full direct connection string in
  `existingSecret` and name its key in `directUrlKey` instead of `directHost`.

It needs Kodus 2.2.13 or later in every service's image: `imageTag`,
and any `services.<name>.image.tag` or `image.digest` you set, which win over
it. 2.2.12 and earlier ignore the direct connection, so migrations, LISTEN and
locks would go through the pooler. Setting the direct connection also moves
Kodus's locks from session locks to rows, which pods still on the old settings
do not see, so stop them for the upgrade that turns the pooler on, and start
them again after it. The HPA does not scale a Deployment up from 0, and the
chart leaves `replicas` to it:

```bash
kubectl -n <ns> scale deploy <release>-api <release>-worker \
  <release>-worker-analytics <release>-webhooks --replicas=0
# If enabled. Not under the HPA, so `helm upgrade` restores its own replicas.
kubectl -n <ns> scale deploy <release>-worker-security-scan --replicas=0
helm upgrade <release> ... -n <ns>
kubectl -n <ns> scale deploy <release>-api <release>-worker \
  <release>-worker-analytics <release>-webhooks --replicas=2   # autoscaling.minReplicas
```

For an HA cluster, both hosts must always reach the current primary (CNPG's
`-rw`, a VIP, HAProxy with Patroni checks). `./scripts/doctor-k8s.sh` reports
`database.locks` and `database.listen`. Full reference:
[PostgreSQL behind a connection pooler](https://docs.kodus.io/how_to_deploy/en/deploy_kodus/postgres_pooler).

### Reusing datastores you already run

Already have Postgres/Mongo/RabbitMQ on the cluster (or managed)? Use `external`
mode. There's a ready-to-edit overlay — `charts/kodus/values-external-example.yaml`:

```bash
helm install kodus . -f values.yaml -f values-external-example.yaml \
  -n kodus --create-namespace
```

**Prerequisites on your existing infra** (the bundled images bake these in; a
vanilla install does NOT have them, and Kodus fails confusingly without them):

- **Postgres** — the `vector` (pgvector) extension must be available (managed
  PG: enable it; self-managed: install the package). Give Kodus a dedicated DB.
- **RabbitMQ** — enable the delayed-message plugin and create the two vhosts:
  ```bash
  rabbitmq-plugins enable rabbitmq_delayed_message_exchange
  rabbitmqctl add_vhost kodus-ai   && rabbitmqctl add_vhost kodus-ast
  rabbitmqctl set_permissions -p kodus-ai  <user> ".*" ".*" ".*"
  rabbitmqctl set_permissions -p kodus-ast <user> ".*" ".*" ".*"
  ```
  The URI vhost must be `kodus-ai`: `amqps://user:pass@host:5671/kodus-ai`.
  Set `consumer_timeout = 7200000` in `rabbitmq.conf`: the 30-minute default
  cuts off reviews that run longer (up to 1h45).
- **MongoDB** — a DB + user with read/write. No extensions needed, but the app
  authenticates against the **`admin`** authSource: create the user in `admin`
  (with a role over your DB), not only inside `kodus_db`, or auth fails at runtime
  with `AuthenticationFailed`.

Mix freely (e.g. external Postgres, bundled Mongo/Rabbit) — each store's `mode`
is independent. Credentials come from Secrets you pre-create, never inline:

```bash
kubectl -n kodus create secret generic kodus-pg    --from-literal=password='...'
kubectl -n kodus create secret generic kodus-rabbit --from-literal=uri='amqps://user:pass@host:5671/kodus-ai'
```

**MongoDB connection string (Atlas `mongodb+srv://`).** An SRV host has no A
record, so `host`/`port` cannot describe it. Store the full URI in the Secret and
point `mongodb.external.uriKey` at it:

```bash
kubectl -n kodus create secret generic kodus-mongo \
  --from-literal=uri='mongodb+srv://<user>:<password>@<cluster-host>/?retryWrites=true&w=majority&authSource=admin'
```

```yaml
mongodb:
  mode: external
  external:
    existingSecret: kodus-mongo
    uriKey: uri
    database: kodus_db       # still selects the database (API_MG_DB_DATABASE)
```

The pods then get `MONGODB_URI` (which the app prefers) instead of
`API_MG_DB_HOST/PORT/USERNAME/PASSWORD`, so the Secret needs no `password` key,
and the `wait-for-deps` init container skips the Mongo TCP check. To drop that
init container entirely (for example when an external port is not reachable by a
plain TCP probe), set `waitForDeps.enabled: false`; the app retries its
connections on its own.

### Datastore security in closed / high-security environments

The **bundled** stores are hardened for the common threat model — verified live on
OpenShift: authentication is enforced (`mongod --auth`; Postgres/RabbitMQ require
credentials — an unauthenticated command is rejected), passwords are auto-generated
into Secrets, Services are `ClusterIP` (never exposed), NetworkPolicy limits access
to Kodus pods, and every container runs non-root with dropped capabilities, seccomp,
and no ServiceAccount token.

What bundled does **not** provide — which is why it's dev/trial, not for locked-down
production:

- **TLS in transit** — bundled Mongo/Postgres/RabbitMQ speak plaintext in-cluster
  (isolated by NetworkPolicy, but not encrypted wire-to-wire).
- **Encryption at rest** — the community images don't encrypt data files.

For air-gapped / regulated / "encrypt everything" environments:

- **`mode: operator` or `external`** — the MongoDB Community Operator, CloudNativePG,
  and RabbitMQ Cluster Operator all support TLS; managed services add encryption at
  rest and backups.
- **An encrypted StorageClass** — encryption at rest for the PVCs, in any mode.
- **Digest-pinned images** — set the store image to a digest instead of a tag
  (`--set mongodb.bundled.image=mongo@sha256:…`) for a reproducible, tamper-evident
  supply chain; mirror them into your registry with `global.imageRegistry`.
- **Secrets via `existingSecret` / `externalSecrets`** + etcd encryption on the
  cluster, so credentials are never inline and are encrypted at rest.

## Secrets

Production should not use inline secrets. Pick one:

- `global.existingSecret: <name>` — a Secret you pre-created with all app keys.
- `global.externalSecrets.enabled: true` — generates `ExternalSecret` resources
  (external-secrets operator): AWS Secrets Manager, Vault, Azure/GCP, etc.

Left inline (dev), empty required keys are auto-generated with the correct format
(`API_CRYPTO_KEY`/`CODE_MANAGEMENT_SECRET` as 32-byte hex; JWT/NextAuth base64;
`NEXTAUTH_SECRET` mirrors `WEB_NEXTAUTH_SECRET`) and are stable across upgrades.

> Using Claude/Anthropic models? The Anthropic API key goes into
> `API_OPEN_AI_API_KEY` — Kodus reads the single LLM key from that slot and picks
> the SDK by model-id prefix.

## Air-gapped installs

No internet from the cluster? Mirror the images to your private registry and set
`global.imageRegistry` — it repoints **every** image at once (app services,
`busybox` for the wait-for-deps init, and the bundled `pgvector` / `mongo` /
`kodus-rabbitmq` images):

```bash
helm install kodus . -n kodus --create-namespace \
  --set global.imageRegistry=registry.internal:5000 \
  --set image.pullPolicy=IfNotPresent \
  ...
```

Images to mirror (tags follow your Kodus release / chart defaults):

```
ghcr.io/kodustech/kodus-ai-web
ghcr.io/kodustech/kodus-ai-api
ghcr.io/kodustech/kodus-ai-worker
ghcr.io/kodustech/kodus-ai-webhook
ghcr.io/kodustech/kodus-mcp-manager       # only if mcp-manager.enabled
ghcr.io/kodustech/kodus-rabbitmq:4.2.2-kodus.1
pgvector/pgvector:pg16                     # bundled Postgres
mongo:8                                    # bundled Mongo
busybox:1.37.0                             # wait-for-deps init
```

`global.imageRegistry` prepends the mirror to the full image path
(`registry.internal:5000/ghcr.io/kodustech/kodus-ai-api:…`), matching the
pull-through / project-mirror layout used by Harbor, Zarf, and most air-gapped
registries. Notes:

- The chart pulls **no** plugins/binaries at runtime — the RabbitMQ plugin and
  vhosts are baked into `kodus-rabbitmq`, and the `kodus-common` dependency is
  vendored (`helm dependency build` needs no registry beyond the mirror).
- `operator` mode also honors `global.imageRegistry` for the CNPG / RabbitMQ CR
  images — but the operators themselves must be mirrored and installed separately.
- Set `image.pullPolicy: IfNotPresent` when images are pre-loaded onto nodes
  rather than served from a registry.

## Verify the deployment

```bash
../../scripts/doctor-k8s.sh -n kodus -r kodus
```

Checks the Helm release, migration Job, workloads, pods, config/secrets (incl.
that `API_CRYPTO_KEY` is valid hex), PVCs, RabbitMQ resource alarms, and the real
health endpoints (`/health`, `/health/ready`, …), probed from inside each pod with
`kubectl exec`. Its first line is the verdict: `Reviews: NOT RUNNING` (exit 1),
`COULD NOT VERIFY` (exit 2: the review checks inside the api did not answer),
`RUNNING, DEGRADED` or `OK` (exit 0).

## Troubleshooting

Run `../../scripts/doctor-k8s.sh -n kodus` first — it flags most of these. For a
redacted support bundle to share with Kodus support:
`../../scripts/collect-diagnostics.sh -n kodus` (secret values are never included).
Still stuck? Reach the Kodus team at **support@kodus.io**, the
[Discord](https://discord.gg/QFzwwmNmdN), or [docs.kodus.io](https://docs.kodus.io).

### Deployment fingerprint

Every install stamps its own configuration onto the ConfigMap, so the first
questions on any ticket — which chart, which Kodus release, which platform,
which datastore modes — have one answer instead of three approximations. The
doctor prints it last, ready to paste, or read it directly:

```bash
kubectl get cm -n kodus -l app.kubernetes.io/part-of=kodus \
  -o go-template='{{range $k, $v := (index .items 0).metadata.annotations}}{{$k}}={{$v}}{{"\n"}}{{end}}' \
  | grep '^kodus.io/'
```

```
kodus.io/chart-version=0.4.3
kodus.io/app-version=2.2.15
kodus.io/platform=kubernetes
kodus.io/datastores=postgres=bundled,mongodb=bundled,rabbitmq=bundled
kodus.io/services=api=2.2.15,mcp-manager=2.2.15,web=2.2.15,webhooks=2.2.15,worker=2.2.15
kodus.io/ingress=ingress
kodus.io/secrets=chart-generated
kodus.io/hardening=networkPolicy=true,pdb=true,autoscaling=true
```

**It is safe to paste in public.** It records which knobs are set, never what they
are set to when the value is yours: no hostnames, no URLs, no secrets, no
identifiers. Nothing is transmitted anywhere — the chart writes it, the cluster
holds it, and you decide whether to share it. `kodus.io/services` is the one to
read when a single service was pinned to a different tag from the rest.

Each workload also carries `app.kubernetes.io/version` set to the image it is
**actually** running, not the chart's `appVersion` — so `kubectl get deploy -L
app.kubernetes.io/version` stays truthful after a `--set imageTag=` or a
per-service override. The bundled datastores are the exception: they run images
this chart does not version, so their label reports the chart's `appVersion` and
their real images come from `kubectl get sts -o wide`.

| Symptom | Cause | Fix |
|---|---|---|
| UI: **"Error saving repositories"** on setup | `WEB_HOSTNAME_API` is `localhost` (or `http`), so the Git provider can't reach the webhook it tries to register | Set `WEB_HOSTNAME_API` to a public hostname and the `API_*_CODE_MANAGEMENT_WEBHOOK` to `https://<host>/<provider>/webhook`. For local testing, front it with a public tunnel/edge. |
| App pods `Init:CreateContainerConfigError` | a container has `runAsNonRoot` but the image runs as root | ensure images run non-root; the bundled busybox init pins `runAsUser`. |
| `mongodb` CrashLoopBackOff, "failed liveness probe" | (fixed) `mongosh --eval` is a heavy Node shell whose cold start blew the exec timeout under load, so liveness SIGKILL'd a healthy mongod | probes now use `tcpSocket` (the port is the signal for a standalone DB) — see [probes](#probe-design). If you re-add an exec probe, keep it out of the liveness hot path. |
| `rabbitmq` CrashLoopBackOff, `Cookie file ... must be accessible by owner only` | (fixed) `fsGroup` re-adds group-rw to the persisted `.erlang.cookie` on every mount → `0660`, which Erlang refuses | an initContainer `chmod 600`s the cookie after the fsGroup relabel. Only bites bundled mode; `operator` mode has none of this. |
| Pods `Pending` forever | no default StorageClass / PVC unbound | set `*.bundled.storage.storageClass`, or use `external`/`operator`. |
| Migration Job never completes | (fixed) the app image entrypoint runs migrations then `exec`s the app, which runs forever — a Job needs its process to exit | the Job overrides only the CMD so the entrypoint still migrates, then exits 0. App pods also self-heal (wait-for-deps + retry); check `kubectl logs -l app.kubernetes.io/component=migrations`. |
| PRs not reviewed / **"No LLM provider configured"** banner | self-hosted requires your own LLM key (BYOK) — the cloud "first 5 reviews free" trial does not apply | set `global.secrets.API_OPEN_AI_API_KEY` (Anthropic keys go here too) or add it in the BYOK settings UI. |
| `ImagePullBackOff` | private images / air-gapped | set `imagePullSecrets` and/or `global.imageRegistry` (see Air-gapped). |
| Browser can't reach `localhost` after port-forward | Chrome resolves `localhost` to IPv6 `::1`; `kubectl port-forward` binds IPv4 | use `127.0.0.1`, or `kubectl port-forward --address 127.0.0.1,::1`. |
| All pods `Unhealthy`/not-ready right after enabling `networkPolicy` | a strict CNI dropped kubelet→pod health-probe traffic under `default-deny` | most CNIs (Calico failsafe, Cilium host policy) special-case node→pod; if yours doesn't, add an ingress rule allowing the node/host. Verify on your CNI before enabling in prod. |
| `helm install` (prod, bundled PG) fails: migration/api can't connect, "server does not support SSL connections" | SSL was enabled against a non-SSL Postgres | fixed — base defaults `API_DATABASE_DISABLE_SSL: "true"` for bundled/operator. For `mode: external` managed PG that enforces TLS, set it back to `"false"`. |

Common commands:

```bash
kubectl get pods,events -n kodus --sort-by=.lastTimestamp | tail
kubectl logs -n kodus -l app.kubernetes.io/name=api --tail=100
kubectl describe pod <pod> -n kodus
```

### Probe design

Health probes are built to be **deterministic**, not dependent on how fast the
node happens to be — inflating timeouts to "wait a bit longer" is an anti-pattern
that makes health flap under load:

- **`startupProbe`** absorbs the whole cold start with *retries* (Node init,
  WiredTiger recovery, Erlang + plugin boot). While it runs, Kubernetes does not
  run the other two — so liveness/readiness carry no `initialDelaySeconds`.
- **`livenessProbe`** is the cheapest deterministic check and only restarts on
  *sustained* failure. It never shells out to a heavy CLI (`mongosh`,
  `rabbitmq-diagnostics`) — a slow shell must not SIGKILL a healthy process.
  Bundled Mongo/RabbitMQ use `tcpSocket`; Postgres uses `pg_isready` (a tiny C
  binary).
- **`readinessProbe`** may run a deeper, native check (`pg_isready`,
  `rabbitmq-diagnostics check_running`, the app's `/health` that also verifies
  RabbitMQ + Postgres). Failing it only removes the pod from its Service — never a
  restart — so a transient blip is non-fatal.

These are dev-convenience defaults for **bundled** stores. In production the
`operator`/`external` stores bring their own, operator-managed health model.

### Availability: replicas, HPA and PDB

Three settings decide how many pods run and how many may be evicted at once.
They interact, and getting the combination wrong breaks node maintenance rather
than the app — which is why the failure is easy to misread.

**Replica floor.** With `autoscaling.enabled` (the default), the HPA owns the
count and a Deployment's `replicas` field is ignored — so the chart feeds each
service's `replicas` in as the HPA's `minReplicas`, keeping the declared value
meaningful instead of dead config. With autoscaling off, `replicas` is used
directly. Either way the *floor* is what matters below.

**PDBs are only generated for services whose floor is above 1.** A
`PodDisruptionBudget` caps **voluntary** disruptions — `kubectl drain`, cluster
upgrades, autoscaler compaction. It does nothing for involuntary ones (node
death, OOM kill); it is a brake on automation, not an availability guarantee.
The arithmetic is `disruptionsAllowed = currentHealthy − minAvailable`, so
`minAvailable: 1` against a single-replica service yields **zero** — evictions
are not slowed, they are forbidden outright and permanently:

```
kodus-api                minAvailable 1, healthy 2 → 1 allowed   ✅
kodus-mcp-manager        minAvailable 1, healthy 1 → 0 allowed   ❌ drain hangs
```

`oc adm drain` then blocks forever, and the error names the *pod*
(`Cannot evict pod as it would violate the pod's disruption budget`) rather than
the PDB — so a node upgrade stalls on what reads as an application problem. A PDB
that blocks every eviction is worse than no PDB: it trades seconds of downtime
for a cluster that can no longer be maintained.

`mcp-manager` and `worker-analytics` default to `replicas: 1`, so they get no
PDB. Give them a floor of 2 and they do:

```bash
--set services.mcp-manager.replicas=2
```

Raising `pdb.minAvailable` to match the floor recreates the same deadlock by
hand, so the chart refuses to render it — the error names the service and shows
the arithmetic:

```
ERROR: pdb.minAvailable is 2 and service "api" has a replica floor of 2, so
disruptionsAllowed = 2 - 2 = 0.
```

Leave it at 1 unless you have a quorum-based workload that genuinely prefers
downtime over losing quorum. If you want the budget to scale with the replica
count instead of pinning to it, use a percentage — `--set pdb.minAvailable=50%`
is accepted as-is, since a percentage can't reach zero the way an integer can.

**Memory is deliberately not an HPA metric.** Each Node process carries a
baseline heap that does not shrink as replicas are added, so `replicas × (usage /
target)` never falls back below the target: the HPA ratchets to `maxReplicas` at
idle and stays there. The visible symptom is not high memory but replica sprawl
exhausting Postgres connections, which reads as an app outage. CPU converges and
is the only metric used. Keep `autoscaling.maxReplicas` in step with
`postgres.bundled.maxConnections` — every replica holds a pool.

### Reserved service names

`postgres`, `mongodb` and `rabbitmq` cannot be used as keys under
`.Values.services`. A service's Service selector is
`{name: <svcName>, instance: <release>, part-of: kodus}`, and the bundled
datastore pods carry exactly those labels with `name` set to the store — so a
service named `postgres` would render a Service that selects the **database**
pods, silently balancing app traffic onto Postgres. The chart fails the render
with a message naming the collision instead of letting it install.

Splitting the labels apart would be the tidier fix, but `Deployment.spec.selector`
is immutable — adding a `component` label would break `helm upgrade` on every
existing release. Failing fast costs nothing and touches no selector.

### Testing the chart

```bash
helm plugin install https://github.com/helm-unittest/helm-unittest --version v1.1.2
helm dependency build charts/kodus     # rebuilds the vendored kodus-common
helm unittest charts/kodus
```

`helm lint` and `kubeconform` validate **form** — is this a well-formed chart, is
each rendered object valid against the API schema. Neither can validate **intent**,
and every bug this chart has actually shipped lived in that gap: a PDB that
forbids every eviction is flawless YAML; so is a webhook URL pointing at the wrong
host, or a `secretKeyRef` naming a Secret no operator creates. The suites under
`charts/kodus/tests/` assert properties of the *rendered output* — the only layer
that catches those. CI runs them on every PR touching `charts/`.

They're packaged out of the release tarball via `.helmignore`; note the leading
slash on `/tests/`, since a bare `tests/` also matches `templates/tests/` and
would silently drop the `helm test` hooks.

**End-to-end, on a real cluster:**

```bash
./scripts/test-kind.sh                              # install on a throwaway kind cluster
./scripts/test-kind.sh --keep                       # …and leave it up to poke at
./scripts/test-kind.sh --upgrade-from origin/main   # install main first, then upgrade to HEAD
./scripts/test-kind.sh --tag latest                 # override the version under test
./scripts/test-kind.sh --cleanup                    # delete the cluster
```

It installs `Chart.yaml`'s `appVersion` by default, not `latest`. `values-dev.yaml`
still sets `imageTag: latest`, and `--set` beats a values file — without that
override the E2E would faithfully prove that a tag nobody installs by default
works, and leave the shipped one unproven.

Rendering correctly and running correctly are different claims. The two bugs this
chart actually shipped — a PDB that forbade every eviction, and a liveness probe
on `/` that tied pod health to server-rendering a whole React page — were valid
YAML and valid Kubernetes objects. Only an install shows them.

`--upgrade-from` covers the failure the chart cannot recover from. Several fields
are immutable once created (`StatefulSet.spec.serviceName`, `Service.clusterIP`,
`Deployment.spec.selector`), so a change can install perfectly on an empty cluster
and still break `helm upgrade` for everyone who already has it. That's why the
datastore `serviceName` issue documented in `templates/datastores/` is a comment
rather than a fix.

CI runs both scenarios in parallel on every PR touching `charts/`
(`.github/workflows/helm-e2e.yml`), with `--strict` so a failing doctor or
`helm test` fails the build. Diagnostics from a failed run are uploaded as an
artifact.

**The `helm test` hooks** (`templates/tests/`) run against a live release via
`helm test kodus -n kodus`:

| hook | asserts |
| --- | --- |
| `test-api-health` | the API answers `/health/simple` through its Service |
| `test-webhooks-health` | the webhooks server answers `/health/ready` through its Service — selector matches, EndpointSlice populated, app up. This is the path a provider POSTs to, and the only service the app never dials itself, so nothing else would notice it being unreachable. |
| `test-datastores` | Postgres, MongoDB and RabbitMQ accept a TCP connection at exactly the addresses `_env.tpl` handed the app — in whatever mode each store is in |

### Releasing the chart

The chart is published to ghcr.io as an OCI artifact. **Merging a bump of
`version` in `charts/kodus/Chart.yaml` to `main` is the release**:
`.github/workflows/chart-release.yml` publishes that version, signs it, and tags
the commit `chart-vX.Y.Z`. Nothing else to run after the merge.

A push to `main` that changes `appVersion` but not `version` fails the workflow
on purpose: that is a Kodus release Helm users would never receive. A change to
`Chart.yaml` that moves neither (a comment, an annotation) publishes nothing.

To publish a commit `main` has already moved past, push its tag by hand:

```bash
git tag chart-v0.2.0 <sha> && git push origin chart-v0.2.0
```

Either way the workflow refuses to publish if a tag and `Chart.yaml`'s
`version` disagree, if that version is **already in the registry**, or if lint,
the unit tests or the schema anti-drift check fail — a bad render is
recoverable, a bad artifact in a registry is not, since consumers may have pulled
it before anyone notices.

Note where that check lives: at **release** time, not on every PR. The invariant
worth protecting is "never two different chart contents under one version", and
that is decided when you publish. Requiring a bump on every merged PR would march
the version forward between releases and leave gaps where 0.3.0 and 0.4.0 were
never published artifacts — chore without control. Bump when you release.

The chart version is independent of `appVersion`, which tracks the Kodus release
(the container image tag). Which part you bump follows from what actually changed:

| change | bump | example |
| --- | --- | --- |
| Only the Kodus release — `imageTag` + `appVersion`, nothing else | **patch** | 0.2.0 → 0.2.1 |
| Chart templates or values, backward compatible | **minor** | 0.2.1 → 0.3.0 |
| Breaking: a value renamed or removed, or a change that needs a reinstall rather than an upgrade | **major** | 0.3.0 → 1.0.0 |

The first row is the common one — roughly three or four self-hosted releases a
month — and it is handled by `bump-app-version.yml`, which opens the PR for you.
The chart itself did not change in that case, which is exactly what a patch bump
says.

That third row is not theoretical: `StatefulSet.spec.serviceName`,
`Service.clusterIP` and `Deployment.spec.selector` are immutable, so touching them
is a major, and the release notes have to say "uninstall and reinstall" out loud.

Once a version is published, installing no longer needs a git clone:

```bash
helm install kodus oci://ghcr.io/kodustech/charts/kodus --version 0.4.3 \
  -n kodus --create-namespace
```

That is what makes `helm upgrade` to a named version, `helm rollback` to a
previous one, and Argo CD / Flux possible at all — a git path is not a chart
source they can pin or diff. **GitHub packages are private by default**: flip the
package to public, or consumers need a pull secret.

#### Verifying what you're about to install

A chart is executable infrastructure: it decides which images run, under which
`securityContext`, holding which RBAC, mounting which Secrets. Whoever can alter
a published chart owns the cluster that installs it. Every release is signed
keylessly with cosign and carries a build provenance attestation, both bound to
the manifest **digest** rather than the tag — a tag can be moved to a different
manifest, a digest cannot.

```bash
# was this built by our release workflow, from a tag, in this repo?
cosign verify ghcr.io/kodustech/charts/kodus:0.4.3 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github.com/kodustech/kodus-installer/\.github/workflows/chart-release\.yml@'

# which commit, workflow and runner produced it?
gh attestation verify oci://ghcr.io/kodustech/charts/kodus:0.4.3 \
  --repo kodustech/kodus-installer
```

There is no signing key to store, leak or rotate — the identity is the workflow's
own OIDC token. A chart pushed by anyone else, including with a stolen registry
credential, produces no valid signature.

> **The package page on GitHub will mislead you.** It renders every OCI registry
> as if it held container images, and it does not know what a Helm chart or a
> cosign signature is. Two consequences:
>
> - A tag named `sha256-<digest>` appears alongside the real versions. That is the
>   **signature of** the chart with that digest, not a chart. cosign stores it
>   under a name derived from what it signed (`:` is not legal in a tag, so it
>   becomes `-`), and `cosign verify` derives that name for you — you never type
>   it.
> - Because the signature is necessarily pushed *after* the chart (a signature
>   binds to a digest, which does not exist until the artifact is pushed), GitHub
>   sorts it first and labels it **Latest**, then builds its "Install from the
>   command line" snippet from it. Copying that snippet gives you
>   `docker pull …:sha256-…`, which fails with `no matching manifest for
>   linux/arm64/v8` — the signature has no filesystem layers and no platform.
>
> Neither is a problem with the chart. Use `helm pull` / `helm install` with the
> version number, never the page's snippet.
>
> Publishing signatures to a separate repository would tidy the listing, at the
> price of every consumer needing `COSIGN_REPOSITORY` set to verify — and whoever
> forgot it would get "no signatures found" and reasonably conclude the chart is
> unsigned. A confusing failure in the one step whose job is to establish trust
> costs more than an untidy page, so the signatures stay where cosign puts them.

On our side of the line: every GitHub Action is pinned by **commit SHA**, with the
version in a trailing comment. A tag like `@v7` is a moving pointer — anyone who
can push to the action's repo can repoint it, and it runs with the job's token on
the next build. **Do not "tidy" those SHAs back into tags.** kubeconform is
checksum-verified against its release `CHECKSUMS` before it executes, and the
release job hashes the packaged chart before any third-party tooling runs, then
re-checks that hash immediately before pushing.

### Logs & observability (Pino + OpenTelemetry)

Kodus emits **structured Pino logs** and **OpenTelemetry** metrics — use the
structure, not keyword grep (a keyword filter hid a real "Validation Failed"
error in our own testing). In production set `API_LOG_PRETTY=false` (JSON).

```bash
# Errors/warnings only — Pino JSON levels (warn=40, error=50, fatal=60):
kubectl logs -n kodus -l app.kubernetes.io/name=api --tail=1000 \
  | grep -aE '"level":(4[0-9]|5[0-9]|6[0-9])|HttpError|Validation Failed'

# Follow ONE request across api/web/worker/webhooks by its requestId:
kubectl logs -n kodus -l app.kubernetes.io/part-of=kodus --prefix --tail=2000 \
  | grep '<requestId>'
```

- **OpenTelemetry**: point the OTel exporter at your collector (Tempo/Jaeger for
  traces, Prometheus for metrics) to trace a failing request end-to-end.
  `OBSERVABILITY_MONGO_ENABLED` persists request metrics; `LANGFUSE_TRACING`
  traces the LLM/review pipeline.
- Ship the Pino JSON logs to Loki/ELK and query by `level`, `requestId`,
  `serviceName` — far better than `grep` across pods.
- `scripts/collect-diagnostics.sh` already extracts the error/warn Pino entries
  into `08-errors-warnings.txt`.

## Security defaults (SOC 2 oriented)

TLS on by default, NetworkPolicy microsegmentation, no ServiceAccount API access,
`readOnlyRootFilesystem` + dropped capabilities + non-root + seccomp on app pods,
pinned image tags, HPA/PDB for availability. `values-dev.yaml` relaxes these for
local use.

A few defaults worth setting explicitly for a hardened production install:

- **`networkPolicy.ingressControllerLabels`** — set this to your ingress
  controller's pod labels (e.g. `app.kubernetes.io/name: ingress-nginx`). Left
  empty, the web/api/webhooks ingress policies fall back to
  `namespaceSelector: {}` (reachable from any namespace). The model is otherwise
  *deny cross-namespace, allow intra-app* — every Kodus pod (incl. the bundled
  datastores) can talk to every other, but nothing outside the release can,
  except the ingress controller into web/api/webhooks. Egress stays open (DNS,
  datastores, LLM APIs); tighten it if your profile requires east-west control.
- **No Kubernetes API access** — the app reads config from env only, so
  `rbac.create` defaults to `false` and the SA token is not mounted. Don't grant
  a namespace-wide `secrets` read "just in case"; scope tightly if a future
  component genuinely needs the API.
- **Bundled datastores** intentionally omit `readOnlyRootFilesystem` (Postgres/
  Mongo/RabbitMQ write to runtime paths outside their data volume). This is a
  dev-convenience trade-off — production should use `operator`/`external`, whose
  images are hardened by their maintainers.
- Secrets should come from `existingSecret`/`externalSecrets`, never inline, in
  production (see [Secrets](#secrets)).

## Additional container environment

All services, migrations and bundled datastores support `extraEnv` (a Kubernetes
EnvVar list) and `extraEnvFrom` (an EnvFromSource list). Both default to empty.

```yaml
services:
  worker:
    extraEnv:
      - name: CUSTOM_FEATURE
        value: "true"
      - name: LANGFUSE_SECRET_KEY
        valueFrom:
          secretKeyRef:
            name: kodus-langfuse
            key: secretKey
    extraEnvFrom:
      - configMapRef:
          name: worker-settings
      - secretRef:
          name: worker-secrets
        prefix: CUSTOM_
mongodb:
  bundled:
    extraEnv:
      - name: GLIBC_TUNABLES
        value: "glibc.pthread.rseq=1"
```

The lists apply to main containers, not init containers or Helm test pods.
External database containers are managed elsewhere; operator-managed containers
must be configured through the operator. Secret and ConfigMap references must
exist in the release namespace, for example via External Secrets.

Existing services.<name>.env and chart-generated environment remain intact.
Additional entries are appended; avoid duplicating names from chart defaults or
existing env maps. Kubernetes gives explicit env precedence over envFrom. For
collisions across envFrom sources, the last source wins. Values are literal YAML,
without Helm tpl evaluation. Quote string values such as "true" and "5432".
Changes to referenced Secrets/ConfigMaps require a rollout to reload environment.

## Skill overrides

Kodus agents read skill files (`SKILL.md`, `references/*`, `overrides/teams/<teamId>.md`)
from the image. `skills.overrides` replaces single files without building a custom
image. Each key is a path under the skills directory, each value is the file text.

```yaml
skills:
  overrides:
    business-rules-validation/SKILL.md: |
      Your custom skill instructions.
    business-rules-validation/overrides/teams/550e8400-e29b-41d4-a716-446655440000.md: |
      Extra rules for this team.
```

- The path must be `<skill>/<file>` or deeper: no leading `/`, no empty, `.` or `..`
  segments. Otherwise the chart refuses to render and names the path.
- Files are stored in a ConfigMap `<release>-skills` and mounted read-only, one
  file at a time, under `skills.mountPath` (default `/usr/src/app/libs/agents/skills`)
  into the services in `skills.services` (default `api`, `worker`, `worker-analytics`).
- Files you do not list keep the content from the image.
- Kodus looks up team overlays at `overrides/teams/<teamId>.md`. Replace the
  example UUID with the team's actual Kodus ID. Kodus appends the team's
  instructions to `SKILL.md`. To replace the base skill text, override `SKILL.md`.
- Pods carry a `checksum/skills` annotation, so changing an override text restarts
  them. Without overrides the chart renders no ConfigMap, volume, mount or annotation.

## EmptyDir size limits

Configure all chart-created emptyDir volumes with a global default or by volume
name. Component overrides are available under services.<name>.emptyDir and
migrations.emptyDir. Bundled datastores use PVCs and have no emptyDir volumes.

~~~yaml
emptyDir:
  defaultSizeLimit: "" # preserve existing volume defaults
  sizeLimits: {}
services:
  worker:
    emptyDir:
      sizeLimits:
        tmp: 2Gi
  web:
    emptyDir:
      sizeLimits:
        writable-0: 512Mi
migrations:
  emptyDir:
    sizeLimits:
      tmp: 1Gi
~~~

Precedence: component sizeLimits[name], global sizeLimits[name], global
defaultSizeLimit, then the existing volume default. Without overrides, tmp stays
100Mi and writable paths use writablePathsSizeLimit (256Mi by default).
The writable-N name corresponds to the zero-based index in writablePaths; update
limits when reordering that list. These settings size existing volumes, without
creating new ones. Limits do not reserve node disk space and remain subject to
available node storage and Pod ephemeral-storage limits.

## Pod scheduling

`nodeSelector`, `tolerations`, `affinity` and `topologySpreadConstraints` set at
the top level apply to every chart-managed pod: the app Deployments, the
migration Job and the bundled datastore StatefulSets. Override them per workload
with the same keys under `services.<name>`, `migrations` or `<store>.bundled`. A
non-empty override **replaces** the top-level value for that key (no merge);
empty falls back to it. Operator-mode datastores are configured through the
operator, not here.

```yaml
# Pin everything to a dedicated node pool
nodeSelector:
  agentpool: kodus
tolerations:
  - key: dedicated
    operator: Equal
    value: kodus
    effect: NoSchedule
# Spread each service's replicas across zones
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: topology.kubernetes.io/zone
    whenUnsatisfiable: ScheduleAnyway
    matchLabelKeys: [app.kubernetes.io/name]
services:
  worker:
    nodeSelector:           # replaces the top-level nodeSelector for the worker only
      agentpool: kodus-workers
```

Values are rendered verbatim. Without `labelSelector`, a constraint's
`matchLabelKeys` scopes the spread to pods with the same label value (here, the
same service); `matchLabelKeys` needs Kubernetes 1.27+.

## GitOps (Argo CD, Flux)

GitOps tools render the chart with `helm template`, which has no cluster access
and no release history. Two chart defaults behave differently there:

- **The migration Job name** is `<release>-migrations-<Release.Revision>`, and the
  revision is always `1` under `helm template`. The name never changes, and a Job
  is immutable, so the next sync cannot update it. Run it as a sync hook through
  `migrations.annotations`, so Argo CD deletes and recreates it on each sync:

  ```yaml
  migrations:
    annotations:
      argocd.argoproj.io/hook: Sync
      argocd.argoproj.io/hook-delete-policy: BeforeHookCreation
  ```

- **Bundled datastore passwords** are generated with `lookup` + random. Without
  cluster access the lookup returns nothing, so every render produces a new
  password. Point each bundled store at a Secret you manage, for example with
  External Secrets (key `password`). The chart then skips its own Secret, and both
  the StatefulSet and the app pods read the existing one:

  ```yaml
  postgres:
    bundled:
      existingSecret: kodus-postgres     # key: password
  mongodb:
    bundled:
      existingSecret: kodus-mongodb
  rabbitmq:
    bundled:
      existingSecret: kodus-rabbitmq
  ```

  Set this before the first install. The datastores read the password only when
  they initialize their volume, so changing the Secret later does not change the
  password the database already uses.

  The app reaches RabbitMQ through a URI that the chart builds with the password
  unescaped, so keep that password alphanumeric. If it has URI-reserved characters
  (`@ : / # %`), add the full percent-encoded URI to the same Secret and set
  `rabbitmq.bundled.uriKey` to its key:

  ```yaml
  rabbitmq:
    bundled:
      existingSecret: kodus-rabbitmq     # keys: password, uri
      uriKey: uri                        # amqp://kodus:<encoded>@<release>-rabbitmq:5672/kodus-ai
  ```
