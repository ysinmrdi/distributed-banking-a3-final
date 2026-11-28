# Distributed Banking Platform — Assignment 3

Kubernetes/Minikube implementation of the distributed banking assignment. Bank A, Bank B, Gateway and Coordinator share one application image. Each shard uses PostgreSQL with a writable primary and a synchronous physical standby; the Coordinator stores durable cross-shard two-phase-commit (2PC) decisions on its own PVC.

The written assignment report is included as `report3.pdf`.

## Published application image (Docker Hub)

The application image used by the Kubernetes deployment is:

`yasinmoradi/distributed-banking-a3:1.0.0`

Docker Hub: https://hub.docker.com/r/yasinmoradi/distributed-banking-a3

The same image runs all four application components. Kubernetes selects the component through each workload's command and environment settings. PostgreSQL uses the official `postgres:16` image; it is not part of the custom application image.

The Docker Hub repository is public. Pulling the image does not require a Docker Hub login. Login is required only when publishing a new image.

On Windows, if Docker registry requests fail with `EOF` or `403`, check Docker Desktop's own proxy settings under **Settings → Resources → Proxies**. A proxy set only in a PowerShell session may not be used by the Docker daemon.

## Windows / Minikube quick start

### Prerequisites

- Windows with Docker Desktop running in Linux-container mode.
- Minikube and PowerShell.
- At least 3 CPU cores and 4 GiB memory available to Minikube.
- A Minikube CNI that enforces Kubernetes NetworkPolicy. For a new profile, the example below uses Calico.
- Internet access to Docker Hub, or access to the configured image mirrors for the official Python/PostgreSQL base images.

For a **new** Minikube profile, create and start it with:

```powershell
minikube start -p banking-a3 --driver=docker --cpus=3 --memory=4096 --cni=calico
minikube addons enable metrics-server -p banking-a3
```

If the `banking-a3` profile already exists, do not delete or recreate it just to follow this guide. Start the existing profile and enable metrics-server:

```powershell
minikube start -p banking-a3
minikube addons enable metrics-server -p banking-a3
```

NetworkPolicy enforcement depends on the CNI. An existing profile must use a CNI that enforces NetworkPolicy for the security test to be meaningful.

### Option A — use the published Docker Hub image (recommended for the instructor)

Run from the project root:

```powershell
.\ops\00-pull-and-load.ps1
.\ops\01-install.ps1
.\ops\02-check.ps1
```

`00-pull-and-load.ps1` pulls the public application image and `postgres:16`, then loads them into Minikube. It also pulls the Python build base needed if the rolling-update diagnostic is run later.

### Option B — build the application image from source

Use this option if you want to reproduce the application image from the supplied Dockerfile:

```powershell
.\ops\00-build-and-load.ps1
.\ops\01-install.ps1
.\ops\02-check.ps1
```

The build script creates the Docker Hub tag and the local convenience alias `banking-a3:local`, then loads the image actually referenced by Kubernetes into Minikube. The local alias is not used by the Kubernetes manifests.

To override the Python package index if the default PyPI endpoint is unreachable, set this before building:

```powershell
$env:PIP_INDEX_URL = 'https://mirrors.aliyun.com/pypi/simple/'
```

### Open the Gateway

In a **separate** PowerShell window, run from the project root:

```powershell
.\ops\03-open-gateway.ps1
```

Keep that window open, then visit `http://127.0.0.1:18085`. The Kubernetes Service also declares NodePort `30085`; the supplied tests use the local port-forward on `18085`.

## Local package checks

Before committing a change, validate all PowerShell script syntax and the Docker Compose model:

```powershell
.\\ops\\18-validate-powershell.ps1
docker compose config --quiet
```

The first command uses PowerShell's built-in parser and does not contact Kubernetes. The second validates `docker-compose.yml` without starting containers.

## Optional Docker Compose run

Docker Compose provides a simplified local API demonstration:

```powershell
docker compose pull
docker compose up -d
```

Open `http://127.0.0.1:18085`. The Compose file defines two application replicas per shard and uses Docker network aliases `bank-a-headless` and `bank-b-headless`, which match the shard map used by the Gateway and Coordinator.

**Docker Compose is not the full assignment deployment.** It uses one PostgreSQL container per shard and does not reproduce Kubernetes StatefulSets, synchronous PostgreSQL replication, HPA, or NetworkPolicy. Use the Minikube deployment for the assignment's high-availability and failure-recovery demonstrations.

To stop the Compose services without deleting persistent data:

```powershell
docker compose down
```

Do not add `-v` unless you intentionally want to delete the Compose database volumes.

## Current database topology in the supplied manifests

The checked-in `k8s/02-db-a.yaml` and `k8s/02-db-b.yaml` represent the **tested, post-failover cluster**. For both shards:

- The original `shard-X-primary` StatefulSet is fenced at `replicas=0`.
- `shard-X-standby-0` is the current writable primary (the historical Pod name is retained).
- `shard-X-rebuilt-0` is the read-only synchronous standby.

For a fresh namespace, `ops/01-install.ps1` selects the original bootstrap manifests from `ops/assets/` at apply time. For an existing namespace, it selects the manifest matching the live DB Service role. It does not overwrite or rewrite the checked-in `k8s/02-db-*.yaml` files.

**Do not manually scale an old Primary StatefulSet back to 1, reuse its old PVC as a primary, or apply an initial DB manifest to a post-failover cluster.** The install and failover scripts check the live topology and stop when the state is unexpected. Do not delete database PVCs if you need to retain the tested balances and recovery state.

This educational project uses development credentials in Kubernetes manifests and Compose. They are coursework credentials, not suitable for production.

## Validation and failure testing

Run the commands below from the project root in PowerShell. Keep the Gateway port-forward started by `ops/03-open-gateway.ps1` running in a separate PowerShell window. The seven scenarios are listed in the same order as the assignment requirements. When a scenario has more than one command, run them in the order shown.

| Order | Required scenario | PowerShell command(s) | What it verifies |
|---:|---|---|---|
| 1 | Application Pod Failure | `.\ops\14-app-pod-failure-under-load.ps1` | Deletes an application Pod under load, checks that a replacement becomes ready, and verifies request handling and financial correctness. |
| 2 | Primary Database Failure | First Shard A: `.\ops\08-primary-failover-a.ps1`; then Shard B: `.\ops\15-primary-crash-failover-b.ps1` | Performs managed database failover, promotes the standby, rebuilds synchronous replication, and checks that committed account data is preserved. |
| 3 | Concurrent Transactions | `.\ops\06-concurrency-check.ps1` | Sends concurrent deposits and withdrawals and verifies that the account balance remains correct. |
| 4 | Coordinator Interruption | `.\ops\07-coordinator-recovery-v2.ps1` | Interrupts the Coordinator after a durable COMMIT decision, then verifies recovery and the 2PC participant states. |
| 5 | Autoscaling Under Load | First: `.\ops\09-autoscaling-load.ps1`; then: `.\ops\10-autoscaling-write-check.ps1` | Generates load to exercise HPA scaling, then checks write correctness. Requires `metrics-server`. |
| 6 | Rolling Update Under Load and Rollback | First: `.\ops\11-rolling-update-diagnostic-v2.ps1`; then: `.\ops\13-failed-update-rollback-check.ps1` | Checks rolling-update behavior under traffic and the failed-update rollback procedure, including financial correctness. |
| 7 | Repeated Client Requests / Idempotency | `.\ops\04-idempotency-check.ps1` | Repeats a deposit and a cross-shard transfer with the same request IDs and verifies that each operation has only one financial effect. |

### Database failover test behavior

The failover scripts support both an original Primary/Standby topology and the supplied post-failover topology:

- **Fresh installation / original topology:** Run `.\ops\08-primary-failover-a.ps1` and then `.\ops\15-primary-crash-failover-b.ps1`. Each script performs its failover procedure when it detects the expected original topology.
- **Supplied post-failover topology:** Both failovers have already been completed. Running the scripts again checks that the promoted Primary, rebuilt synchronous Standby, Service routing, and replication state are healthy; it exits without repeating the disruptive failover.
- Do not manually scale old Primary StatefulSets back to 1, restore an old Primary, or apply original pre-failover database manifests to a cluster that already contains post-failover data.
- If a script detects an unexpected intermediate topology, it stops rather than guessing which database is writable. Inspect the live cluster before proceeding.

### Quick command sequence

1. `.\ops\14-app-pod-failure-under-load.ps1`
2. `.\ops\08-primary-failover-a.ps1` followed by `.\ops\15-primary-crash-failover-b.ps1`
3. `.\ops\06-concurrency-check.ps1`
4. `.\ops\07-coordinator-recovery-v2.ps1`
5. `.\ops\09-autoscaling-load.ps1` followed by `.\ops\10-autoscaling-write-check.ps1`
6. `.\ops\11-rolling-update-diagnostic-v2.ps1` followed by `.\ops\13-failed-update-rollback-check.ps1`
7. `.\ops\04-idempotency-check.ps1`

Non-destructive final verification after both managed failovers:

```powershell
.\ops\16-final-audit.ps1
```

The project also includes scripts and manifests for inspecting PostgreSQL synchronous replication, checking NetworkPolicies, and verifying Coordinator transaction recovery.

**Failover scope:** Shard B's test intentionally stops PostgreSQL abruptly and then uses an operator-run script to fence the old Primary, promote the standby, create a replacement synchronous replica, and persist the resulting manifest. This demonstrates managed recovery after an abrupt crash, not an autonomous failover controller.

Writes accept an optional `request_id`. Reuse the identical request ID when retrying an operation whose outcome is uncertain; a new ID requests a new financial operation. The endpoint `/transactions/{transaction_id}` exposes cross-shard transaction status. See `ops/README.md` for operational cautions and details.

## Build and publish the Docker Hub image (maintainer only)

After updating the source code and confirming the Docker Hub repository `yasinmoradi/distributed-banking-a3` is public:

```powershell
docker login
.\ops\00-build-and-load.ps1
.\ops\17-publish-dockerhub.ps1
```

The Kubernetes manifests are pinned to the versioned tag `yasinmoradi/distributed-banking-a3:1.0.0`. If the image contents change for a later submission, increment the version in `ops/lib/image.ps1`, `Dockerfile` build metadata, `k8s/03-apps.yaml`, and `docker-compose.yml` together before publishing.
