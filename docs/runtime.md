# Kody Runtime on self-hosted

Kody Runtime runs a pull request's system for real: it boots the base and the PR side in isolated machines, replays
probes against both, and reviews what changed in behaviour. It also gives Kody and custom agents a code sandbox. This
guide installs it next to a [Docker Compose install of Kodus](compose.md).

It has two halves:

- **Control plane**, on the Kodus host, in Compose: the hub (the cells' endpoint), the runtime-worker (Runs, setups,
  sandboxes), and OpenBao (the org secrets). They use the Postgres and RabbitMQ Kodus already runs.
- **Cells**, on one or more Linux hosts (the Kodus host itself works): the cell agent, its egress proxy and resolver,
  its credential injector and its reaper, as systemd units. Machines run under gVisor (`runsc`) in the host's Docker.

```mermaid
flowchart LR
    subgraph kodus["Kodus host (docker compose)"]
        api["api / worker"] -->|"sandbox, env sessions :3430 (internal)"| rw["runtime-worker"]
        rw -->|"mTLS :3411 (internal)"| hub["runtime-hub"]
        api -->|"write-only AppRole"| bao["runtime-openbao"]
        hub -->|"hub AppRole: mints a token per claim"| bao
        hub --- pg[("Postgres: kodus_db, kodus_runtime, kodus_openbao")]
        bao --- pg
        rw --- mq[("RabbitMQ")]
    end
    subgraph cellhost["Cell host (systemd)"]
        cell["kodus-cell (agent)"] --> eg["kodus-cell-egress (proxy + resolver)"]
        cell --> inj["kodus-cell-injector"]
        cell --> m["machines under runsc"]
        m -->|"only way out"| eg
    end
    cell -->|"wss + mTLS :3410"| hub
    inj -->|"the claim's token (from the hub), TLS :8200"| bao
    cell -->|"evidence upload :3420"| rw
    browser["browser"] -->|"signed evidence URLs :3420"| rw
```

## License

Kody Runtime runs on the Teams and Enterprise plans, like heavy mode and Ultra review. It needs a Kodus license key
whose `plan` is Teams or Enterprise (any variant, such as `enterprise_managed`) and that has not expired. Install it where
the product reads it: `KODUS_LICENSE_KEY` in `.env` (Helm: the API's environment), or **Settings > License** in the app.

The installer does not start any Runtime component without such a key:

| Path | What happens without a Teams or Enterprise key |
|---|---|
| `scripts/runtime/install.sh` (and `--check`) | Refuses before generating or starting anything, and says why: no key, a key on another plan (with its plan), an expired key (with the date), or a key it cannot read |
| `scripts/runtime/upgrade.sh` | Refuses before stopping anything |
| `scripts/runtime/compose.sh up`, `start`, `restart`, `create` | Refuse; other commands (`ps`, `logs`, `config`, `down`) work |
| Cell hosts | A cell registers only with a token the API mints, and the API mints none for an unlicensed organization (the Cells page says so) |

It reads `KODUS_LICENSE_KEY` of `.env` and, with the bundled Postgres, the keys stored in the app (one per
organization; any one on Teams or Enterprise is enough). It decodes the key's payload and does not verify its signature: the API
does, and the API is the real gate (an organization whose plan does not run it gets 404 on every
Runtime route and cannot create a cell registration token). The key is never printed; the messages name where it was
found, its plan and its expiry.

`--skip-license-check` (`install.sh`, `upgrade.sh`; `KODUS_RUNTIME_SKIP_LICENSE_CHECK=1` for `compose.sh`) goes on
without the check, for a key the installer cannot read: stored in the app with an external Postgres. The API still refuses the Runtime to an organization whose plan does not run it.

`scripts/doctor.sh` (and `doctor-k8s.sh`, for the API's `KODUS_LICENSE_KEY`) reports whether a key runs
Kody Runtime and until when; a Runtime installed without one is a `?` line.

## Status: images that do not exist yet

No product release carries the Runtime yet and no cell release has run, so **no registry holds these images**
(`runtime/images.lock`, column `status`):

| Component | What it is | Where it will be published | Today |
|---|---|---|---|
| `hub`, `worker` | Control plane (`docker-bake.hcl` targets `runtime-hub`, `runtime-worker`) | `ghcr.io/kodustech/kodus-runtime-hub`, `-worker` | Built by no workflow |
| `cell` | Every cell binary, distroless (`apps/runtime-cell/Dockerfile`) | `ghcr.io/kodustech/kodus-runtime-cell` | Release workflow written, never run |
| `builder` | Rootless BuildKit with the gVisor overlay fix; digest pinned in the cell | `ghcr.io/kodustech/kodus-runtime-builder` | Digest known (`07f92635…`, the one `apps/runtime-cell/cmd/cell/config.go` pins), not pushed |
| `sandbox` | Code sandbox tool image with the guest agent | not decided | Built by no workflow |
| `browser` | Browser runner for browser probes | not decided | Built by no workflow |
| `microvm-kit` | Firecracker, jailer, guest kernel, rootfs | not decided | Not built (phase P2) |

The third-party images are upstream, unmodified and pinned by digest: OpenBao 2.7.2, `registry:3`, Alpine 3.20 (the
holder and the egress/injector containers), BusyBox 1.36 and `pgvector/pgvector:pg16` (the one-shot `runtime-init`,
which gets only the product's Postgres admin variables of `.env`, not the whole file).

### Pointing at local builds meanwhile

Build from a `kodus-ai` checkout that has `apps/runtime` (branch `kody-runtime/pr` today, kodus-ai PR 2641), then name each image with
`KODUS_RUNTIME_<COMPONENT>_IMAGE` and use the release `unreleased`. These variables, like every other test hook of the
scripts, are honoured only with `KODUS_RUNTIME_TEST_MODE=1` (ignored with a warning otherwise), and `sudo` drops
the caller's environment: pass them on the command line, never with `sudo -E`:

```bash
# in kodus-ai
docker buildx bake runtime-hub runtime-worker --load                     # kodus-runtime-hub:local, kodus-runtime-worker:local
docker buildx build --load -t kodus-runtime-cell:local -f apps/runtime-cell/Dockerfile apps/runtime-cell
docker buildx bake runtime-sandbox --set runtime-sandbox.platform=linux/$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/') --load
docker buildx bake runtime-builder --set runtime-builder.platform=linux/amd64 \
  --set runtime-builder.tags=<your registry>/kodus-runtime-builder:local --push   # its reproducible output cannot be --load-ed

# in kodus-installer, control plane
sudo env KODUS_RUNTIME_TEST_MODE=1 KODUS_RUNTIME_HUB_IMAGE=kodus-runtime-hub:local KODUS_RUNTIME_WORKER_IMAGE=kodus-runtime-worker:local \
    scripts/runtime/install.sh --release unreleased --hub-host <host>

# on the cell host (the images must be in that host's Docker)
sudo env KODUS_RUNTIME_TEST_MODE=1 KODUS_RUNTIME_CELL_IMAGE=kodus-runtime-cell:local KODUS_RUNTIME_SANDBOX_IMAGE=kodus-runtime-sandbox:local \
    KODUS_RUNTIME_BUILDER_IMAGE=<your registry>/kodus-runtime-builder@sha256:<digest> \
    scripts/runtime/cell-host.sh install --bundle ./cell-host --release unreleased --token-file token
```

The product images must also carry the Runtime (its API routes and migrations): until a product release does, build
`api`, `worker` and `web` from the same checkout and set `KODUS_REGISTRY`/`IMAGE_TAG` to them. `KODUS_REGISTRY` also
names the RabbitMQ image, so tag `ghcr.io/kodustech/kodus-rabbitmq:4.2.2-kodus.1` into that registry as well
(`docker tag ghcr.io/kodustech/kodus-rabbitmq:4.2.2-kodus.1 <registry>/kodus-rabbitmq:4.2.2-kodus.1`). The builder image's
digest must be the one the cell pins (`cmd/cell/config.go`); a local `docker build` gives another digest, so either
push the reproducible build to a registry of your own under that digest or pass the digest you built with
`KODUS_RUNTIME_BUILDER_IMAGE`. Without a registry, `docker buildx build --load -t kodus-runtime-builder:local
apps/runtime-cell/builder-image` loads it on the cell host (bake's `--load` fails there: its `rewrite-timestamp` output
conflicts with `unpack`).

## What this guide covers

One path: Kodus in Docker Compose, the Runtime's control plane next to it, and cells on Linux hosts with rootful
Docker and gVisor (`runsc`, installed for you), as systemd units. Kubernetes and air-gapped installs are not part of
it yet.

## Host requirements

### Kodus host (control plane)

- The Compose install of Kodus, pinned to a release (`IMAGE_TAG`, not `latest`), with Docker Compose v2.
- Ports: `3410/tcp` reachable from every cell host (the hub; mTLS after enrollment), the evidence server reachable from cell
  hosts and from users' browsers through your TLS proxy (it listens on `127.0.0.1:3420`, plain HTTP), `8200/tcp` reachable from cell hosts
  (OpenBao, TLS). `3411` and `3430` stay on the Compose network.
- About 1 GB of memory for the hub, the runtime-worker and OpenBao together. Each runs under a limit, so a leak in one
  never takes the product down with it: OpenBao 512 MB and 1 CPU, the hub 1 GB and 1 CPU, the runtime-worker 2 GB and
  2 CPUs, `runtime-init` 512 MB and 1 CPU. `RUNTIME_<OPENBAO|HUB|WORKER|INIT>_MEM_LIMIT` and `..._CPUS` in `.env`
  change them (then `scripts/runtime/install.sh`).

### Cell host, `docker-gvisor`

| Requirement | Minimum | Recommended | Checked |
|---|---|---|---|
| Linux distribution | any with systemd | Ubuntu 22.04 or 24.04 (the dev cell runs Ubuntu, aarch64) | systemd present |
| Architecture | x86_64 or aarch64 | | yes |
| Kernel | 4.14.77 (gVisor's minimum) | 5.10 or later | yes |
| Docker Engine | 24.0, rootful | 25.0 or later (API 1.44: faster boots and resets) | yes, and rootless is refused |
| gVisor | `runsc` registered as runtime `runsc` | installed by `cell-host.sh` (release pinned in `runtime/gvisor.tsv`) | yes |
| cgroup | v1 works | v2 (the limits of `kodus-cell.slice` hold) | warning |
| Disk under `/var/lib/kodus-cell` | 20 GB free | 100 GB on XFS or btrfs (reflink: a PR's build reads the environment's build state through a clone; on ext4 it goes through overlay and most Node builds run twice) | yes |
| Disk under Docker's data root (`docker info`: Docker Root Dir) | 10 GB free | 40 GB or more: the cell's images and each claim's builds land there, beside every other container of the host (a data root other than `/var/lib/docker`: `--extra-cell-args "-docker-data-root <dir>"`) | yes |
| Memory | 4 GB the cell may commit (MemTotal less the reserve) | 16 GB for more than one claim at a time | yes |
| Tools | `curl`, `openssl`, `tar`, `bzip2`, `sha512sum` | | yes |
| Network | out to the hub (3410), OpenBao (8200), the evidence server (3420), the Git API, and the hosts on the egress allow-list | | the hub is checked |

`-gvisor-container-disk` (a cap on each machine's writable layer) needs overlay2 on XFS with `pquota`, btrfs or zfs;
it is off by default.

## Install

### 1. Control plane

On the Kodus host, from this repository, after `scripts/install.sh` brought Kodus up and a Teams or Enterprise license
key is installed ([License](#license)):

```bash
sudo scripts/runtime/install.sh --hub-host runtime.example.com \
    --openbao-host 10.0.0.5 --evidence-url https://runtime-evidence.example.com
```

The Runtime's scripts run as root and `runtime/state` is root's: the scripts refuse a `runtime/state` (or a parent of
it inside this checkout, `runtime/`) that is a symbolic link, is not owned by root or is writable by other users. Root
runs this checkout's scripts, so keep the checkout root's (`sudo chown -R root:root <checkout>`, then `sudo git pull` to
update it). An install made by an earlier version left `runtime/state` to uid 1000: check that it holds no symbolic link
(`sudo find runtime/state -type l`), then `sudo chown root:root runtime && sudo chown -R root:root runtime/state` and
run `install.sh` again. With the Runtime installed, `scripts/install.sh` (the product's) also runs with `sudo`.

- `--hub-host`: the name or address cell hosts use for the hub; it goes in the hub's certificate.
- `--openbao-host`: where cell hosts reach OpenBao (default: the hub host); goes in OpenBao's certificate. Set
  `--openbao-bind` to the interface that address is on (default `127.0.0.1`: only this host). For a cell on the Kodus
  host itself use the Docker bridge address, e.g. `--openbao-host 172.17.0.1 --openbao-bind 172.17.0.1`.
- `--evidence-url`: the public URL of the evidence server, `https://<name>` of your TLS proxy, which forwards to
  `127.0.0.1:3420`. Cells upload there and browsers open signed links to it. The evidence server speaks plain HTTP
  and listens on loopback only. `--evidence-insecure-http` accepts plain HTTP instead: an `http://` URL (default
  `http://<hub-host>:3420`, a one-label `--hub-host` only; the runtime-worker never takes an IP) and a bind beyond
  loopback (`--evidence-bind`, default `0.0.0.0` with this flag); uploads and links then cross the network
  unencrypted, and `generate.sh` says so on every run. Without the flag it refuses an `http://` URL and a
  non-loopback `--evidence-bind`, including one an earlier install stored.
- `--pg-sslmode`, `--pg-ca-file`: TLS to Postgres for every Runtime client (OpenBao, the hub, the runtime-worker, the
  product's read roles, `runtime-init`). With an external Postgres (`USE_LOCAL_DB=false`, or a host other than
  `db_kodus_postgres`/`db_kodus_pgbouncer`) the default is `verify-full` against the system's CAs; `--pg-ca-file
  <file>` names the CA that signs the server's certificate instead (kept in `runtime/state/pki/pg-ca.pem`, `none`
  drops it). The bundled Postgres, on the Compose network, stays `disable`. Another mode only with
  `--pg-sslmode require|verify-ca|disable`, with a warning.
- `--git-api`: the Git API cells download tarballs from (default `https://api.github.com`; GitHub Enterprise:
  `https://<host>/api/v3`). It must be the same on every cell.
- `--hub-proxy-protocol-from <addresses or CIDRs>`: the TCP proxies in front of the hub's port 3410 that send a PROXY
  header (`RUNTIME_HUB_PROXY_PROTOCOL_FROM`, comma-separated; kept across runs, `none` clears it). Default none: the
  hub takes each peer's socket address.
- `--sandbox-provider runtime`: sends the review's code sandbox to the cell (`SANDBOX_PROVIDER=runtime` for the API and
  the worker). Leave it for after the smoke check; until then `.env`'s choice stays.

What it does, in this order: checks the license ([License](#license)), pins the images for the release (`runtime/compatibility.tsv`, `runtime/images.lock`),
generates the secrets and certificates (`scripts/runtime/generate.sh`), creates the Postgres roles and databases
(`runtime-init`), the RabbitMQ user `kodus_runtime`, starts OpenBao, the hub (which applies the Runtime migrations),
recreates the API and the worker with the Runtime env (the API applies the product migrations), applies the read
grants once the tables exist, and starts the runtime-worker. OpenBao's first start registers the AppRoles from the
generated files, the admin one included: once `install.sh` is done, move
`runtime/state/openbao/server/admin-secret-id` offline, next to the unseal key (it says so; see [OpenBao](#openbao)). A re-run (and `upgrade.sh`, which runs it) recreates the
API and the worker only when their merged configuration changed (image, env, mounts), and says so before it does:
Kodus is unavailable to its users while they start. `uninstall.sh` restarts them too, without the Runtime env.

From then on `scripts/install.sh` keeps the Runtime env on the API and the worker, and
`scripts/runtime/compose.sh` is `docker compose` over both files (`compose.sh ps`, `compose.sh logs -f runtime-hub`).

### 2. Organizations and the registration token

`install.sh` releases Kody Runtime to every organization that exists (release track `alpha`). One that signs up
later: `scripts/runtime/release-track.sh --all --track alpha` (it lists them without flags; it runs as the
product's Postgres admin through `runtime-init` and prints no credential).

As the org owner, in Kodus: **Kody Runtime → Settings → Cells → Create registration token**. Single use, valid 15
minutes, shown once; the commands next to it never contain it (you paste it into a hidden prompt). The same page
revokes a pending token, and a registered cell is revoked from the Environments page.

### 3. Cell host

Copy `runtime/state/cell-host/` from the Kodus host to the cell host: the hub's and OpenBao's CAs and their
addresses, no credential and no CA key (the cell's injector reads a claim's secrets with the token the hub mints for
that claim). Clone this repository there too, then:

```bash
sudo scripts/runtime/cell-host.sh check --bundle ./cell-host     # optional: what is missing
read -rs KODUS_CELL_REGISTRATION_TOKEN && export KODUS_CELL_REGISTRATION_TOKEN   # paste the token, Enter
sudo --preserve-env=KODUS_CELL_REGISTRATION_TOKEN scripts/runtime/cell-host.sh install --bundle ./cell-host   # or --token-file token
```

No flag needs a value written by hand. The cell
registers with the token's topology, and takes its claim ceiling from the host: a claim may ask up to the memory the
cell may commit and the host's CPUs; a claim that asks nothing gets 4 GB and 2 CPUs.

The memory the cell may commit is MemTotal less a reserve for everything else on the host. `install` sets the reserve
to what the host uses when it runs (MemTotal less MemAvailable) plus 1 GB for the cell itself, and `upgrade` keeps it;
`check` refuses a host where what is left holds no 4 GB claim. A cell on the Kodus host itself (or next to any other
app) needs a reserve that covers that app at its peak, not at the moment of the install: Kodus with the control plane
(the API, the worker, the web app, Postgres, RabbitMQ, MongoDB, the hub, the runtime-worker and OpenBao) plus 1 GB;
read their peak with `docker stats` and pass `--memory-reserve-mb <that>`, or cap the cell with
`--memory-allocatable-mb`. A dedicated host can take a smaller reserve.

`install` checks the host, installs gVisor's `runsc`, `containerd-shim-runsc-v1` and the `gvisor-bin/` sidecars next to
`runsc` (the sentry among them) from the pinned release after checking its SHA-512 (and the published one), registers `runsc` with Docker (`runsc install`, then a Docker reload, not
a restart), copies the cell release's binaries out of the cell image into `/opt/kodus-cell/releases/<release>`,
builds the observer image from them, enrolls the cell (`cell register`, token in the environment, never on the command
line), creates the cell-local CA and the egress, injector and observer certificates,
writes `/etc/kodus/cell/cell.yaml` and `cell.env`, and enables these units:

| Unit | What |
|---|---|
| `kodus-cell-injector.service` | Credential injector, in a container on Docker's default bridge, control port `127.0.0.1:9445`; listens at `10.214.0.3:8443` on the internal `kodus-cell-enforcers` network and takes connections from the egress's address there only. Reads a claim's org secrets from OpenBao with the token the hub minted for that claim; holds no OpenBao identity |
| `kodus-cell-egress.service` | Egress proxy, resolver (the same process: the proxy accepts exactly the addresses the resolver handed out) and the registry/Go mirror; control port `127.0.0.1:9443`; sends an org secret's host to the injector on `kodus-cell-enforcers` (`10.214.0.2`) |
| `kodus-cell.service` | The agent, on the host as root; bound to the egress (claim networks are joined to that container) |
| `kodus-cell-reaper.timer` | One reaper pass a minute: destroys every machine past its hard expiry, whatever anyone renews |
| `kodus-cell.target` | The three services, restarted in order |
| `kodus-cell.slice` | The three services run in it (`Slice=`); installed, never enabled or started on its own |

The egress and the injector containers run as uid 65532 with no capability, no new privileges, a read-only root and
bounded memory and tasks; each unit hands its own directory under `/etc/kodus/cell` (and the egress its mirror cache)
to that uid before it starts, so `/etc/kodus/cell/egress` and `/etc/kodus/cell/injector` belong to 65532 on a running
host. The units are kodus-ai's (`apps/runtime-cell/deploy/docker-gvisor`, vendored in `runtime/cell/systemd`);
`cell-host.sh` fills their placeholders (`@DOCKER@`, `@WORKDIR@`, the slice's limits) and refuses one it does not know.

What bounds the cell on a shared host:

- The memory admission (above): the cell takes a claim only while its memory fits what the cell may commit.
- Each claim's containers carry Docker memory and CPU limits of the claim's size (4 GB and 2 CPUs when it asks none).
- `kodus-cell.slice`: the cell's units together get `MemoryMax` (default: the
  memory the cell may commit), `CPUQuota` (default: 75% of the host's CPUs) and `TasksMax` (default 4096);
  `--slice-memory-max-mb`, `--slice-cpu-quota` and `--slice-tasks-max` change them, and `upgrade` keeps them. The
  slice holds the agent and the processes it starts; the claims' containers run under Docker's own cgroup, bounded by
  their Docker limits, not by the slice.
- Not turned on: the cell's per-claim aggregate cgroup limits (`-gvisor-claim-limits required`, off by default). They
  need Docker on the systemd cgroup driver, `runsc` registered with `--systemd-cgroup`, and a root slice per cell
  that the host owns; `cell-host.sh` sets up none of them.

The egress and the injector share `kodus-cell-enforcers` (`10.214.0.0/29`, internal, outside the claims'
`10.213.0.0/16`). `check` and `install` refuse a host where a Docker network or a route overlaps either, and a port
the cell needs on `127.0.0.1` that another program holds (`9443` and `9445`, published by the egress and injector
units, cannot move: Portainer's `9443` has to; the agent's metrics `9466` moves with `--metrics-port`). If the
enforcers subnet is taken, `--enforcers-subnet <a free /29>` (the egress takes `.2`, the injector `.3`; `upgrade`
keeps it); on an installed cell also `docker network rm kodus-cell-enforcers` before the upgrade. The claims' pool is
not a setting of the cell: move the other network off it.

The agent bundles the host's public roots (`/etc/ssl/certs/ca-certificates.crt`, or RHEL's or Alpine's: `check` names
the one it finds) with the injector's CA (`-cell-ca-cert /etc/kodus/cell/injector/cell-ca.pem`, the certificate only)
into `/var/lib/kodus-cell/work/trust/` at start, and mounts it read-only into every machine of a claim with org
secrets, so an HTTPS call to a secret's host trusts the injector. Java services are not covered: they need the CA
(`/etc/kodus/cell-ca.pem` inside the machine) in their own truststore.

Options: `--memory-reserve-mb N` and `--memory-allocatable-mb N` (above), `--egress-allow` (the hosts every claim may reach; default the image registry, npm and the Debian, Ubuntu and
Alpine mirrors), `--upstream-dns` (default `1.1.1.1:53`; set your resolver on a closed network), `--sandbox-pool N`
(blank sandboxes kept ready, counted in the memory admission), `--sandbox-memory-mb N` and `--sandbox-cpus N` (each code
sandbox's size; default 2048 MB and 2 CPUs, kept across upgrades), `--workdir` (the claims' scratch and state; put it
on a disk of its own on a shared server), `--extra-cell-args "<flags>"` (more flags for the cell agent, appended to
`CELL_ARGS`), `--gvisor-archive` (offline),
`--dry-run` (changes nothing on the host: what `install`, `upgrade`, `rollback` or `rotate-local-pki` would write goes under
a staging directory, `--dry-run-dir` or a new one under `$TMPDIR`, and what they would run on Docker, systemd and the
enrollment is printed; a later real install never reads it).
`upgrade` keeps every one of these (they are in `/etc/kodus/cell/cell.env`); pass a flag again to change it.

### Fleet host images (a cell base)

A host image for a fleet provider holds the cell installed and never enrolled; each host made from it enrolls itself
at first boot with the bootstrap file its provider writes (JSON `hubUrl`, `hubCa`, `token`):

```bash
sudo scripts/runtime/cell-host.sh install --fleet-bootstrap /tmp/kodus-enroll.json   # no --bundle, no token
sudo /opt/kodus-cell/host/cell-host.sh seal                                           # last step before saving the image
```

`install --fleet-bootstrap` installs gVisor, the cell release, the config and the units as `install` does, but
registers nothing, makes no certificate and starts nothing. `kodus-cell-enroll.service` waits (`--wait-timeout`,
300 s) for the file, runs `cell register -bootstrap`, then writes the cell id, the hub address and the cell-local PKI;
the injector, egress and cell units start only after it succeeded, and a host that has an identity skips it. The
image holds no OpenBao credential and no OpenBao address (it takes no bundle), so a fleet cell's injector runs without
a secret store. `seal` removes the cell's workload, the identity, the local keys and certificates, the cell id, the
bootstrap file and `/tmp/kodus-*`, and stops the cell last (the hub seeing it gone is the signal the host is sealed);
the release, gVisor, Docker's images and the work directory stay.

## Verify

```bash
sudo scripts/runtime/smoke.sh --org <organizationId>
```

It checks that OpenBao is unsealed, the hub healthy, the runtime-worker running and a cell connected; then it opens a
code sandbox on a cell through the runtime-worker's listener, with the same signed requests the product sends, runs a
command in it, reaches a host on the sandbox's allow-list (`github.com`), and is refused a host off it
(`example.com`). The organization id is `SELECT uuid FROM organizations` in the product database. On the cell host the
refusal is in `journalctl -u kodus-cell-egress`.

Then, in the product: the Runtime settings page lists the cell; `@kody runtime` on a test PR of a connected repository
runs.

### A whole install on a throwaway VM

`scripts/runtime/test-local-install.sh --kodus-ai <kodus-ai checkout>` (macOS with OrbStack) creates an Ubuntu VM,
runs `install.sh` and `cell-host.sh install` there with no hand-written flag, waits for the cell to register and
connect, runs `smoke.sh` (a code sandbox claim under runsc), uninstalls both halves and deletes the VM (`--keep`
leaves it). Until the Runtime images are published, the hub and the runtime-worker run from the checkout's source,
the cell from binaries built from it, and the token is recorded as the runtime-worker records the API's (the product
API is not started: `KODUS_RUNTIME_TEST_NO_PRODUCT`).

## Upgrade

```bash
sudo scripts/runtime/upgrade.sh --release <new product release> --openbao-admin-secret-id /secure/openbao-admin-secret-id \
    --backup-dir /backups/runtime-$(date +%F) --unseal-key-out /secure/unseal-$(date +%F).key
```

It waits for the claims in flight to end, stops the runtime-worker, backs up, then re-runs `install.sh`: OpenBao, whose
policies, claim token role and AppRole settings it re-applies with the admin AppRole (`openbao-admin.sh apply`:
OpenBao's `initialize.hcl` only runs on an empty store), then the hub (Runtime migrations, additive), the API (product
migrations), the grants, the worker last. It needs `curl` and `python3` on the Kodus host. Then upgrade each cell to a
cell release of the same row of `runtime/compatibility.tsv`:

```bash
sudo scripts/runtime/cell-host.sh upgrade --release <cell release>
```

The cell release's images are pinned by digest in `runtime/images.lock`; `--cell-image` or `--cell-bin-dir` point at a
local build instead. `upgrade` stages the new release beside the running one (binaries, observer image,
`cell.yaml`, `cell.env`, units, under `/opt/kodus-cell/releases/<release>`); a failure there leaves the running cell as
it was. Then it waits for the claims live on the cell (acquiring, ready or held, read from the agent's metrics)
to end, up to `--drain-timeout` minutes (default 30), and refuses past it without restarting anything; `--force`
restarts at once and ends their Runs. The agent has no drain mode, so a claim that arrives during the wait is waited
for too. Only then does `current` move and the cell restart. `rollback` waits the same way.

The hub always goes first: a newer cell's hello carries fields an older hub refuses. `cell-host.sh rollback` puts the
previous cell release back by hand (with the images and the units it ran with; a release installed before the units
were kept leaves the current ones, which pass flags it does not know);
`install.sh --release <previous>` rolls the control plane back (the Runtime's migrations only add tables).

## Backup and restore

```bash
sudo scripts/runtime/backup.sh --out /backups/runtime --unseal-key-out /secure/openbao-unseal.key
```

- `kodus_runtime.dump`, `kodus_openbao.dump` (every org secret, encrypted under the unseal key), `runtime-state.tar.gz`
  (passwords, CAs and keys, AppRole role ids, settings), `MANIFEST`.
- The **unseal key** is written apart and the script refuses to put it inside `--out`. Keep it where the dumps are not:
  without it the vault dump cannot be read; with both, anyone can.
- The **AppRole secret-ids** (the API's, the hub's, and the admin's while it is still in `runtime/state`: they log in
  to OpenBao) are not in `runtime-state.tar.gz` either: they go to `<unseal-key-out>.credentials.tar.gz`, next to the
  unseal key, and travel with it. The admin secret id normally lives offline already, next to the unseal key: keep it
  there. OpenBao's `pgpass` is not saved: `install.sh` writes it again from `secrets.env`.
- The product database (and its `runtime_secrets` metadata) is the product's own backup. `--with-evidence` adds the
  evidence volume (30 days of screenshots and logs).
- Cell hosts: `cell-host.sh backup --out cell.tgz` saves the identity, local PKI, config and the bake catalog
  (`/var/lib/kodus-cell/state/bakes`). Re-registering a cell instead makes a new cell.

Restore after the product database: `sudo scripts/runtime/restore.sh --from /backups/runtime --unseal-key
/secure/openbao-unseal.key` (it reads `/secure/openbao-unseal.key.credentials.tar.gz` too; `--credentials <file>` when
it was moved), then `sudo scripts/runtime/install.sh`. The restore refuses an archive entry that is not a regular file
or a directory, and a credentials archive that holds anything but the secret-ids.

## OpenBao

OpenBao holds the organizations' secrets (`runtime-kv`). It initializes itself on its first start
(`runtime/openbao/config/initialize.hcl`, vendored from kodus-ai): no root token survives and no recovery key exists.
No standing identity reads a secret:

| Identity | Files (`runtime/state/openbao/server/`) | What it can do |
|---|---|---|
| AppRole `kodus-runtime-api` | `api-role-id`, `api-secret-id` (mounted in the API) | write, replace and delete org secrets and environment credentials; never read them back |
| AppRole `kodus-runtime-hub` | `hub-role-id`, `hub-secret-id` (mounted in the hub) | mint, per claim, a short-lived token bound to the claim's org (and its pinned environment credentials), and revoke it when the claim ends; reads no secret, writes no policy |
| claim token | none: the hub hands it to the cell with the claim | read that claim's org secrets (or its pinned environment credentials), nothing else; orphan, not renewable, at most 6 hours |
| AppRole `kodus-runtime-admin` | `admin-role-id`, `admin-secret-id` (offline after the first start) | break-glass: rotate or revoke the AppRoles' secret ids, revoke a token by accessor, re-apply the shipped policies; reads no secret |

Cell hosts hold no OpenBao credential: no AppRole is made for an injector, and `generate.sh` has no
`--injector-org`.

**After the first start**, move `admin-secret-id` offline, next to the unseal key: OpenBao read it once and never
reads it again, and it can rewrite the Runtime's policies. `generate.sh` never makes a new one for an existing
OpenBao. `upgrade.sh --openbao-admin-secret-id <file>` brings it back for one run.

**Break-glass** (`scripts/runtime/openbao-admin.sh`, vendored from kodus-ai; `curl` and `python3`; it prints no token
or secret id):

```bash
export BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=runtime/state/openbao/ca.pem \
    BAO_ADMIN_ROLE_ID_FILE=runtime/state/openbao/server/admin-role-id BAO_ADMIN_SECRET_ID_FILE=/secure/openbao-admin-secret-id
admin() { sudo --preserve-env=BAO_ADDR,BAO_CACERT,BAO_ADMIN_ROLE_ID_FILE,BAO_ADMIN_SECRET_ID_FILE scripts/runtime/openbao-admin.sh "$@"; }
# Rotate the hub's secret id: a new one to a file, deploy it, then end the others.
admin rotate-secret-id kodus-runtime-hub /root/hub-secret-id.new
sudo install -m 0640 -o root -g 60420 /root/hub-secret-id.new runtime/state/openbao/server/hub-secret-id
sudo scripts/runtime/compose.sh up -d --force-recreate runtime-hub
admin revoke-other-secret-ids kodus-runtime-hub /root/hub-secret-id.new.accessor
# A leaked secret id, or a leaked token (a claim token, a hub or API session), by its accessor:
admin revoke-secret-id-accessor kodus-runtime-api <accessor>
admin revoke-token-accessor <accessor>
# The admin's own secret id, after each use:
admin rotate-secret-id kodus-runtime-admin /secure/openbao-admin-secret-id.new
BAO_ADMIN_SECRET_ID_FILE=/secure/openbao-admin-secret-id.new admin revoke-other-secret-ids kodus-runtime-admin /secure/openbao-admin-secret-id.new.accessor
```

The API's secret id is rotated like the hub's, then `compose.sh up -d --force-recreate api`. `apply` re-applies the
shipped policies, the claim token role and the AppRoles' settings; `upgrade.sh` runs it.

**A state from before the admin AppRole** (`openbao/server/injector-role-id` and no `admin-role-id`): no identity can
change that OpenBao, so `install.sh`, `generate.sh` and `upgrade.sh` refuse it. Re-create it: stop `runtime-openbao`,
drop the database `kodus_openbao` (its org secrets are lost: the organizations enter them again), remove
`runtime/state/openbao/server/injector-*` and `api-*`, run `install.sh`.

## Uninstall

- Control plane: `sudo scripts/runtime/uninstall.sh` removes the services and recreates the API and the worker without the
  Runtime; data stays. `--purge-data --i-have-a-backup` also drops `kodus_runtime`, `kodus_openbao`, the roles, the
  RabbitMQ user, the evidence volume and `runtime/state`.
- Cell host: `sudo scripts/runtime/cell-host.sh uninstall --purge` removes what `install` put there and nothing else:
  the units, the cell's containers, networks and volumes (`kodus-cell-enforcers` included), the images `install` pulled
  or built (listed in `/etc/kodus/cell/installed`; an image the host had before stays), `/etc/kodus/cell`,
  `/opt/kodus-cell` and the cell's `work/`, `state/` and `mirror-cache/` in the work directory it ran with (`--workdir`,
  read from `cell.env`); the work directory itself only when `install` created it and nothing else is left in it.
  `--remove-runsc` also
  unregisters gVisor and removes `runsc`, its shim and `gvisor-bin/`, only when `install` installed them; a `runsc` the
  host had before stays. Without `--purge` the identity, the config, the releases, the work directory and the images
  stay. Then revoke the cell in Kodus: `POST /runtime/cells/<cell id>/revoke` as the org owner.

## Network and permissions reference

| Port | Service | Who connects | TLS |
|---|---|---|---|
| 3410 | runtime-hub | cells: `/cells/register` (token), `/cells` (WebSocket), `/cells/renew` | Runtime CA; client certificates after enrollment |
| 3411 | runtime-hub, internal | runtime-worker only (compose network) | mTLS, worker CA, CN `runtime-worker` |
| 3420 | runtime-worker evidence, on `127.0.0.1` (plain HTTP) | your TLS proxy, for cells (upload) and browsers (signed URLs) | your proxy; another bind only with `--evidence-insecure-http` |
| 3430 | runtime-worker sandbox/env sessions | API, worker (compose network) | HMAC-signed requests |
| 8200 | runtime-openbao | API and hub (compose network), cell injectors (with a claim's token), `openbao-admin.sh` | OpenBao CA |
| 9443, 9445, 9466 | cell egress, injector, agent metrics (`--metrics-port`) | the agent, on the cell host's loopback; checked free before install | cell-local CA (the agent verifies them with it only, and the hub with the hub CA only) |

RabbitMQ user `kodus_runtime` on the product vhost (set by `install.sh` on the bundled broker; on an external broker,
create it with these): configure `^(workflow\.jobs\.runtime_(run|control)\.queue|amq\.gen-.*)$`, write
`^(workflow\.exchange|workflow\.exchange\.runtime_retry|workflow\.exchange\.dlx|workflow\.jobs\.runtime_(run|control)\.queue|amq\.gen-.*)$`
(the dead-letter exchange: RabbitMQ checks write access to it whenever the worker declares its queues),
read `^(workflow\.exchange|workflow\.jobs\.runtime_(run|control)\.queue|amq\.gen-.*)$`, and on `workflow.exchange` the
topic permissions write `^workflow\.jobs\.created\.RUNTIME_PUBLISH$`, read `^workflow\.jobs\.(\*|created)\.RUNTIME_(RUN|CONTROL)$`.

Postgres roles (`runtime/sql/runtime-roles.sql`): `kodus_runtime` owns `kodus_runtime`; `kodus_runtime_reader` reads
the Runtime tables the product reads; `kodus_runtime_secrets_reader` reads only `organization_id, secret_id, name,
hosts` of `runtime_secrets`; `openbao` owns `kodus_openbao`. On an external Postgres the admin in `.env` needs
`CREATEROLE` and `CREATEDB`.

## Files

| Path | Secret | What |
|---|---|---|
| `runtime/state/` (gitignored, root's: directories 0700, files 0600) | yes | Everything generated: `secrets.env`, env files, `pki/`, `openbao/`, `cell-host/`. The files a container mounts (`pki/` but the worker CA key, `openbao/ca.pem`, `openbao/server/`, `openbao/policies/`) are 0640, group 60420, which the containers join with `group_add` and no login user is in |
| `runtime/state/openbao/server/unseal.key` | the vault | OpenBao's static unseal key |
| `runtime/compatibility.tsv`, `runtime/images.lock`, `runtime/gvisor.tsv` | no | What fits what, by digest |
| `runtime/state/openbao/server/admin-secret-id` | yes | The admin AppRole's secret id: offline after OpenBao's first start |
| `runtime/openbao/`, `runtime/sql/`, `runtime/cell/systemd/`, `scripts/runtime/openbao-admin.sh` | no | Vendored from `kodus-ai` (`scripts/runtime/sync-from-kodus-ai.sh --from <kodus-ai> --check`) |
| `/etc/kodus/cell/` on a cell host | yes | Identity from the hub, cell-local CA, config |

## Troubleshoot

| Symptom | Cause | Fix |
|---|---|---|
| `install.sh`: `not licensed for Kody Runtime` | No license key of this install is on Teams or Enterprise, or it expired; the lines above name each key found | A Teams or Enterprise key in `KODUS_LICENSE_KEY` of `.env` or Settings > License ([License](#license)) |
| `install.sh` refuses, but the key is in Settings > License and Postgres is external | The installer reads stored keys from the bundled Postgres only | The same key in `KODUS_LICENSE_KEY` of `.env`, or `--skip-license-check` |
| The Cells page refuses a token (404) | The organization's plan is not Teams or Enterprise, or it is not on the `alpha` track | Install the key; `release-track.sh --all --track alpha` |
| `install.sh`: the 'hub' image … is not published | No Runtime release yet | [Local builds](#pointing-at-local-builds-meanwhile) |
| `install.sh`: pin the product release | `IMAGE_TAG=latest` | Set a release listed in `runtime/compatibility.tsv` |
| `runtime-hub` restarting: `refused in the production image` | A dev switch reached the production image | Remove it; the hub takes no `RUNTIME_DEV_*` or plaintext mode |
| `runtime-openbao` unhealthy: `password authentication failed for user "openbao"` | `runtime-init` did not run, or `runtime/state` from another install | `RUNTIME_INIT_MODE=roles scripts/runtime/compose.sh run --rm runtime-init` |
| `runtime-openbao` exits: storage cannot be decrypted | Wrong `unseal.key` for this database | Restore the key that matches the dump |
| `cell-host.sh check`: runsc is not registered | gVisor missing | `cell-host.sh install` installs it |
| `cell-host.sh check`: `/dev/kvm` is missing | No KVM on this host | Use `docker-gvisor`, or a bare-metal / nested-virtualization host |
| `cell register`: `registration_refused` `expired` / `unknown_or_used` | Token older than 15 minutes, or used | A new token |
| `cell register`: `topology_mismatch` | `cell register -topology` given by hand, not the token's | Leave `-topology` out: the cell takes the token's |
| `journalctl -u kodus-cell`: `-local-ca is required`, `-ca and -local-ca share a CA key`, or `-cell-ca-cert is also ...` | A `cell.yaml` from before 2026-11-13 (`ca: trust.pem`, both CAs in one file), or two of the hub CA, the cell-local CA and the injector CA on one key | `cell-host.sh upgrade` rewrites `cell.yaml` with `ca: identity/ca.pem` and `localCa: local-ca.pem` |
| `cell register`: TLS error | `--hub-host` not in the hub certificate, or the wrong CA | `generate.sh --hub-host <name the cell uses> --rotate-certs`, then restart the hub |
| A machine fails to start: `sidecar "gvisor_sentry" not usable` | `runsc` installed without the `gvisor-bin/` directory its release ships | `cell-host.sh install` reinstalls the pinned release with it; a `runsc` of your own needs `gvisor-bin/` next to it |
| `journalctl -u kodus-cell`: `the runsc runtime is not installed in this Docker` | Docker restarted without its daemon.json runtimes | `runsc install` and `systemctl reload docker` |
| The cell connects but takes no work | It waits for both alert feeds (egress, injector) | `systemctl status kodus-cell-egress kodus-cell-injector` |
| A sandbox with secrets: `curl` to the secret's host fails certificate verification | The agent runs without `-cell-ca-cert` (`journalctl -u kodus-cell` has `machine_trust.unconfigured`), or the service is Java | `cell-host.sh upgrade` writes the flag; for Java, the CA in the service's truststore |
| `journalctl -u kodus-cell-injector`: `network connect` fails | `10.214.0.0/29` is taken on this host | Another subnet in `cell.env` (above) |
| Sandbox smoke: `sandbox_off` | `RUNTIME_SANDBOX_URL` or the sealing key missing on the product | Re-run `install.sh` |
| Evidence links do not open | `--evidence-url` not reachable from browsers | Point your TLS proxy at `127.0.0.1:3420` and set `--evidence-url https://<proxy name>` |
| Builds fail on `RUN apt-get` | The package host is not on the allow-list | `--egress-allow` with your mirrors, then `cell-host.sh upgrade` |
