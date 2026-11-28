# PowerShell operating guide (Windows)

Run commands from the project root unless stated otherwise. Scripts use Minikube profile `banking-a3`, namespace `banking`, and local Gateway port `18085`. Keep a separate PowerShell window running `.\ops\03-open-gateway.ps1` for API-based tests.

## Application image

The Kubernetes workloads for Bank A, Bank B, Gateway and Coordinator use one public application image:

`yasinmoradi/distributed-banking-a3:1.0.0`

The image reference is centralized in `ops/lib/image.ps1` and must match `k8s/03-apps.yaml` and `docker-compose.yml`. PostgreSQL is a separate official image, `postgres:16`.

### Use the published image

After starting Minikube and enabling `metrics-server`:

```powershell
.\ops\00-pull-and-load.ps1
```

This pulls the public application image and PostgreSQL image, prepares the Python base image required by the rolling-update build test, and loads the runtime images into Minikube. A Docker Hub login is not required to pull this public image.

### Build from source instead

```powershell
.\ops\00-build-and-load.ps1
```

This pulls or reuses the official Python/PostgreSQL images (with a configured mirror fallback), builds the application from the supplied Dockerfile, tags it as both the public versioned reference and the local alias `banking-a3:local`, then loads the public reference and PostgreSQL into Minikube. The Kubernetes manifests use the public versioned reference, not the local alias.

To use a different Python package index during a source build, set `$env:PIP_INDEX_URL` before running the build script. The default is `https://pypi.org/simple`.

### Publish a new image (maintainer only)

After running `docker login` and building the image:

```powershell
.\ops\17-publish-dockerhub.ps1
```

The Docker Hub repository must exist and be public. Pulling is anonymous; pushing requires an authenticated account with write access.
If registry requests fail with `EOF` or `403` on Windows, verify Docker Desktop's proxy under **Settings → Resources → Proxies**; shell proxy variables alone may not configure the Docker daemon.

## Install, check, verify

1. `.\ops\01-install.ps1` applies manifests. For an empty namespace it selects the original bootstrap DB manifests from `ops/assets/`. For an existing namespace it selects the DB manifest matching the live Service role. It never rewrites the checked-in `k8s/02-db-*.yaml` files.
2. `.\ops\02-check.ps1` prints workloads and checks the actual writable database Pod according to DB Service selectors; this works before and after failover.
3. `.\ops\03-open-gateway.ps1` starts the persistent port-forward. Open `http://127.0.0.1:18085`.
4. `.\ops\16-final-audit.ps1` checks the current twice-failed-over topology without writes or Pod deletion. It requires the Gateway port-forward and is specifically for the post-failover state.

For a new Minikube profile, a typical Windows/Docker Desktop start is:

```powershell
minikube start -p banking-a3 --driver=docker --cpus=3 --memory=4096 --cni=calico
minikube addons enable metrics-server -p banking-a3
```

A profile that already exists should be started rather than deleted/recreated. NetworkPolicy enforcement requires a CNI that supports NetworkPolicy.

## Static validation

Run these checks before committing or sharing the project:

```powershell
.\\ops\\18-validate-powershell.ps1
docker compose config --quiet
```

These commands validate PowerShell syntax and the Compose configuration; they do not change the Minikube cluster.

## Supplied database topology

The repository stores the tested post-failover database manifests. In the active post-failover topology, `shard-a-standby-0` and `shard-b-standby-0` are the writable primaries; `shard-a-rebuilt-0` and `shard-b-rebuilt-0` are synchronous replicas. The original `shard-a-primary` and `shard-b-primary` StatefulSets remain at 0 replicas.

The original bootstrap manifests are preserved under `ops/assets/`. Do not scale old primary StatefulSets back to 1 or restore their old PVCs as primaries. The install and failover scripts check the live topology and stop on unexpected states. Do not delete PVCs if you need to retain account balances and recovery results.

## Required assignment tests (run individually)

Keep the Gateway port-forward active. Run tests one at a time; failure-injection and rollback scripts are disruptive.

| Test | Script | Notes |
|---|---|---|
| Application Pod failure | `ops/14-app-pod-failure-under-load.ps1` | Replaces one Bank A Pod during concurrent read/write traffic. |
| Shard A controlled failover | `ops/08-primary-failover-a.ps1` | On original topology, performs the failover; on supplied post-failover topology, verifies health only. |
| Shard B crash and managed failover | `ops/15-primary-crash-failover-b.ps1` | On original topology, crashes/fences the old primary and promotes/rebuilds; on supplied post-failover topology, verifies health only. |
| Concurrent transactions | `ops/06-concurrency-check.ps1` | Checks concurrent deposits/withdrawals and balance correctness. |
| Coordinator interruption | `ops/07-coordinator-recovery-v2.ps1` | Interrupts Coordinator after durable COMMIT; do not run alongside other writes. |
| Autoscaling under load | `ops/09-autoscaling-load.ps1`, then `ops/10-autoscaling-write-check.ps1` | Requires metrics-server. |
| Rolling update and rollback | `ops/11-rolling-update-diagnostic-v2.ps1`, then `ops/13-failed-update-rollback-check.ps1` | Run sequentially; both use the versioned application image as the original version. |
| Idempotency | `ops/04-idempotency-check.ps1` | Repeats deposit and cross-shard transfer with identical request IDs. |

The seven failure/validation scenarios in assignment order are:

1. `.\ops\14-app-pod-failure-under-load.ps1`
2. `.\ops\08-primary-failover-a.ps1`, then `.\ops\15-primary-crash-failover-b.ps1`
3. `.\ops\06-concurrency-check.ps1`
4. `.\ops\07-coordinator-recovery-v2.ps1`
5. `.\ops\09-autoscaling-load.ps1`, then `.\ops\10-autoscaling-write-check.ps1`
6. `.\ops\11-rolling-update-diagnostic-v2.ps1`, then `.\ops\13-failed-update-rollback-check.ps1`
7. `.\ops\04-idempotency-check.ps1`

## Guarantees and limitations

- Gateway retries an uncertain write using the same `request_id`; callers must also reuse the same ID when retrying an uncertain request. A new ID is a new operation.
- No autonomous standby-election operator is included. Failover uses explicit fencing and operator-run scripts; this is managed failover, not automatic failover.
- A PostgreSQL Pod showing `Running` is not proof of financial integrity. The scripts also check balances, `pg_prepared_xacts`, 2PC participant states and synchronous streaming replication.
- Kubernetes manifests and Compose use development credentials for coursework only; they are not production secrets or production security settings.
- Docker Compose is a simplified local API demonstration. It does not provide the Kubernetes database replication, StatefulSets, HPA or NetworkPolicy behavior.
- Do not run destructive tests concurrently, re-run a partial failover, or delete PVCs. If a failure script stops unexpectedly, inspect the live Kubernetes state before retrying.
