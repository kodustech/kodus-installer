# Changelog — Kodus Helm chart

Chart versions, not Kodus releases. The Kodus release a chart version installs is
its `appVersion`, listed with each entry.

Which part gets bumped follows from what changed: **patch** when only the Kodus
release moves, **minor** for backward-compatible chart changes, **major** when a
value is renamed or removed, or when a change needs a reinstall rather than an
upgrade. See [Releasing the chart](README.md#releasing-the-chart).

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

Only versions published to the registry are listed. A version merged but never
published (0.2.3 to 0.2.7, 0.3.0, 0.3.1, 0.3.3, 0.3.5, 0.3.6) is folded into the
next published one.

## [Unreleased]

### Added

- `services.<name>.extraVolumes` and `extraVolumeMounts`: Volume and VolumeMount
  lists appended to a service's pod and container, for example a projected
  ServiceAccount token or a CA bundle. Empty by default; nothing changes for
  existing installs.

## [0.5.0] — 2026-12-15 · Kodus 2.2.15

### Added

- `services.worker-security-scan` (#100): the deep scan worker, alpha, off by
  default. It runs `WORKER_ROLE=security-scan` with a 4Gi memory limit and the
  worker's 10Gi `/tmp`, and stays out of the HPA at its own `replicas` (new
  per-service `autoscaling: false`). It needs `ALPHA_FEATURES=true`, supported
  by Kodus 2.2.15 (kodus-ai#2958).

## [0.4.3] — 2026-12-15 · Kodus 2.2.15

Patch: only the Kodus release moved. No chart templates changed.

### Changed

- `appVersion` / `imageTag` → `2.2.15` (#103).

## [0.4.2] — 2026-12-09 · Kodus 2.2.14

Patch: the Kodus release moved, and one template fix that had no version of its
own rides along.

### Changed

- `appVersion` / `imageTag` → `2.2.14` (#98).

### Fixed

- Bundled datastores set `fsGroupChangePolicy: OnRootMismatch`, so a kubelet
  restart (node or k3s upgrade) no longer leaves the bundled RabbitMQ pod
  NotReady until it is recreated (#94, kodus-ai#2894). #94 changed
  `kodus-common/templates/_security.tpl` without bumping the chart, so 0.4.2 is
  the first published version that has it.

## [0.4.1] — 2026-11-30 · Kodus 2.2.13

Patch: only the Kodus release moved. No chart templates changed.

### Changed

- `appVersion` / `imageTag` → `2.2.13`, the first Kodus release that reads the
  direct connection. This is the first chart version that can turn on
  `postgres.operator.pooler` or `postgres.external.directHost` without overriding
  `imageTag`.
- The README's pooler section names the minimum release and the upgrade order:
  scale `api`, `worker`, `worker-analytics` and `webhooks` to 0, upgrade, then
  scale them back (#87).

## [0.4.0] — 2026-11-26 · Kodus 2.2.12

### Added

- Kodus behind a PostgreSQL pooler (#82): `postgres.operator.pooler` adds a
  CloudNativePG `Pooler`; `postgres.external.directHost` / `directPort` /
  `directUrlKey` send migrations, LISTEN and locks straight to PostgreSQL when you
  run your own PgBouncer. It needs Kodus 2.2.13, and Kodus 2.2.12, which this
  version pins, ignores the direct connection: use chart 0.4.1.

### Fixed

- The default-deny NetworkPolicy hid the CloudNativePG instances from the
  operator, so failover broke on CNIs that enforce policies (#82).
- `doctor-k8s.sh` no longer reports OK when the review checks did not run, and it
  reports crash loops, OOM kills and RabbitMQ alarms. The support bundle redacts
  every file (#84).

## [0.3.7] — 2026-11-24 · Kodus 2.2.12

Covers 0.3.5 and 0.3.6, which were merged but never published (#83).

### Added

- `nodeSelector`, `tolerations`, `affinity` and `topologySpreadConstraints`, at
  the top level and per workload (#77).
- `mongodb.external.uriKey`: pods read `MONGODB_URI` (e.g. `mongodb+srv://`) from
  the existing Secret (#77).
- `migrations.annotations` on the migration Job, e.g. for an Argo CD sync hook,
  and `<store>.bundled.existingSecret` for the bundled data stores (#77).

### Changed

- `appVersion` / `imageTag` → `2.2.11`, then `2.2.12`.

### Fixed

- `chart-release.yml` publishes, signs and tags `chart-vX.Y.Z` when a version bump
  lands on `main`. It used to wait for a tag pushed by hand, which is how 0.3.5
  and 0.3.6 were skipped (#83).

## [0.3.4] — 2026-11-09 · Kodus 2.2.10

Patch: `appVersion` / `imageTag` → `2.2.9` (0.3.3), then `2.2.10`.

## [0.3.2] — 2026-10-29 · Kodus 2.2.7

### Added

- `extraEnv` and `extraEnvFrom` on the app services, the migration Job and the
  bundled PostgreSQL, MongoDB and RabbitMQ, and configurable `emptyDir` limits
  (#68).

### Changed

- `appVersion` / `imageTag` → `2.2.7`.

## [0.2.10] — 2026-10-27 · Kodus 2.2.6

### Fixed

- The bundled RabbitMQ is pinned to `kodus-rabbitmq:4.2.2-kodus.1`, which sets
  `consumer_timeout = 7200000`. With the 30 min default, long reviews died with
  `PRECONDITION_FAILED`. An external broker needs the same setting (#67).

## [0.2.9] — 2026-10-24 · Kodus 2.2.6

### Fixed

- `API_GITHUB_PRIVATE_KEY` and `API_GITHUB_CLIENT_SECRET` reach the pods. #56 set
  out to do this, but its merge carried only the version bump, so GitHub App
  authentication kept failing with "GitHub App is not configured" (#62).

## [0.2.8] — 2026-10-23 · Kodus 2.2.6

Covers 0.2.3 to 0.2.7, which were never published.

### Changed

- `appVersion` / `imageTag` → `2.1.31`, `2.2.4`, `2.2.5`, then `2.2.6`.
- The bundled MongoDB is pinned to `mongo:8.3.13`, what the floating `mongo:8`
  resolved to, so no install moves backwards. MongoDB 8.3 does not start on Linux
  kernels 6.19+ (SERVER-121912): on those nodes set
  `mongodb.bundled.image=mongo:8.2.11`. `doctor-k8s.sh` flags it (#64, #66).

### Fixed

- `values-dev.yaml` gives the API 1Gi: Kodus 2.2.6 peaks at ~575Mi while booting
  and was OOMKilled at 512Mi (#64).

## [0.2.2] — 2026-07-30 · Kodus 2.1.28

Fixes a shutdown bug and exposes the settings around it. The Kodus release is unchanged.

### Fixed

- **Workers were SIGKILLed 30 seconds into a 10-minute drain.** The chart set no
  `terminationGracePeriodSeconds` at all, so Kubernetes applied its 30s default
  while the app's `API_WORKER_DRAIN_TIMEOUT_MS` was 600000. The shutdown path was
  dead code — killed twenty times over before it could finish — on every rollout,
  every HPA scale-down and every node drain, leaving in-flight jobs orphaned in
  `PROCESSING`. Nothing rendered invalid: the two numbers simply disagreed, in
  different files, one of them implicit.

  The grace period is now **derived** from the drain timeout plus a buffer, so the
  two cannot drift apart again. Draining is defined as "stop consuming and let the
  queue reclaim the work", not "finish it" — a review job may legitimately run 105
  minutes, and no grace period can accommodate that without making node drains
  take hours.

### Added

- `API_WORKER_DRAIN_TIMEOUT_MS` (60s) and `terminationGraceBufferSeconds` (30s),
  both now visible and tunable instead of implicit.
- `WORKFLOW_STALE_JOB_REAPER_CRON` and `WORKFLOW_STALE_JOB_TIMEOUT_MINUTES`, from
  Kodus 2.1.28. These matter more here than under Compose: OOMKill delivers no
  SIGTERM at all, so a worker can vanish with its job still claimed, and the
  reaper is the only thing that reclaims it. The threshold stays above the 105min
  job-abort and 150min claim timeouts — a lower one would kill live work and call
  it cleanup, surfacing as random job loss under load.

## [0.2.1] — 2026-07-30 · Kodus 2.1.28

Patch: only the Kodus release moved. No chart templates changed.

### Changed

- `appVersion` / `imageTag` → `2.1.28`. Opened by `bump-app-version.yml`, its
  first real run: it confirmed all five images exist at that version and installed
  the chart on a kind cluster with them before raising the PR.

### Fixed

- Three tests asserted the shipped `appVersion` literally, so they failed on this
  very bump — the automated PR that exists to make Kodus releases routine broke
  the build instead. One of them had also gone quietly vacuous: it used the next
  real release number as "a version different from `appVersion`", and once
  `appVersion` caught up, the assertion passed whether or not the override was
  honoured. All three now pin a version no release will carry.
- `bump-app-version.yml` validated only that the chart *installs* with the new
  images. The PR it opens receives no checks at all — GitHub does not run
  workflows on a `GITHUB_TOKEN` PR — so anything past the install check reached
  `main` unverified, which is how the above landed. It now runs lint, the unit
  tests and the schema anti-drift check before opening the PR.

### Documented

- The GitHub package page shows the cosign signature (`sha256-…`) as **Latest**
  and builds its `docker pull` snippet from it, because it renders every registry
  as if it held container images. Copying that command fails with
  `no matching manifest`. Both READMEs now say so, and say why the signatures are
  not moved elsewhere to hide it.

## [0.2.0] — 2026-07-29 · Kodus 2.1.27

First published version. Earlier chart versions existed only in git and were
installed from a checkout, so this is where the history usefully starts.

### Added

- **Published to `ghcr.io` as a signed OCI artifact.** Installing no longer needs a
  clone: `helm install kodus oci://ghcr.io/kodustech/charts/kodus --version 0.2.0`.
  Every release carries a keyless cosign signature and a provenance attestation,
  both bound to the manifest digest rather than the tag — a tag can be moved to a
  different manifest, a digest cannot. See
  [Verifying what you're about to install](README.md#verifying-what-youre-about-to-install).
- **Deployment fingerprint** on the ConfigMap — chart version, effective Kodus
  version, platform, datastore modes, per-service tags, ingress vs route, secret
  source, hardening flags. `doctor-k8s.sh` prints it ready to paste into a support
  ticket. It records which knobs are set, never what they are set to when the value
  is yours: no hostnames, no URLs, no secrets, and nothing is transmitted anywhere.
- **`helm test` hooks for the webhooks service and the datastores.** The webhooks
  hook probes `/health/ready` through the Service, which is the only way to catch a
  broken selector or an unpopulated EndpointSlice on the one service the app never
  dials itself. The datastore hook opens a TCP connection using the same env block
  the app pods get, in whatever mode each store is in.
- **`doctor-k8s.sh --profile prod|dev`.** Health checks stay strict under both;
  production-readiness findings drop to warnings under `dev`, so a local trial
  stops reporting intentional configuration as failure.

### Changed

- **`imageTag` is now pinned** (`2.1.27`) instead of `latest`, and matches
  `appVersion`. A floating tag cannot survive a published chart:
  `helm rollback kodus 0.2.0` restores values, not image content, so the images
  would re-resolve to whatever is newest and the rollback would silently do
  nothing. `values-dev.yaml` deliberately keeps `latest`.
- **`app.kubernetes.io/version` reports the image a workload is actually running**,
  resolved the same way `deployment.yaml` resolves it, rather than the chart's
  `appVersion`. Anyone who set `--set imageTag=` previously got a label confidently
  stating the wrong release. The bundled datastores keep `appVersion` — they run
  images this chart does not version.

### Fixed

- **PodDisruptionBudgets no longer forbid every eviction.** A PDB was generated for
  every service including single-replica ones, where `minAvailable: 1` against one
  healthy pod yields `disruptionsAllowed = 0` — not slower evictions but no
  evictions, ever, with `kubectl drain` hanging on the pod and naming the pod
  rather than the PDB. PDBs are now generated only above a replica floor of 1, and
  the chart refuses to render a `pdb.minAvailable` that recreates the deadlock.
- **The web liveness probe uses `/api/health`** instead of `/`. Probing `/`
  server-rendered the whole sign-in page, tying pod health to the React tree, so a
  rendering regression on one page read as a dead pod and CrashLooped the service.
- **The doctor no longer reports a healthy rollout as an outage.** Pods draining
  their `terminationGracePeriod` after `helm upgrade` counted as failures; they are
  now an informational warning.
- **A service named after a bundled datastore fails the render.** `postgres`,
  `mongodb` and `rabbitmq` under `.Values.services` would produce a Service whose
  selector matches the *database* pods, silently balancing app traffic onto
  Postgres. Splitting the labels is not possible on an existing release —
  `Deployment.spec.selector` is immutable — so the chart fails fast with a message
  naming the collision.

### Known limitations

Stated because a green CI badge does not cover these:

- The E2E installs the `values-dev` profile. **The production configuration —
  `networkPolicy`, PDB and autoscaling enabled — has never been installed on any
  cluster**, and kind's default CNI would not enforce NetworkPolicy anyway.
- OpenShift `Route` and `SecurityContextConstraints` are rendered and
  schema-validated, never installed.
- Only `bundled` datastores are exercised. `external` and `operator` modes are
  rendered only.
- The bundled datastore StatefulSets reference a ClusterIP Service rather than a
  headless one. Harmless at `replicas: 1`, and unfixable in place — both
  `serviceName` and `clusterIP` are immutable. See the comments in
  `templates/datastores/`.
