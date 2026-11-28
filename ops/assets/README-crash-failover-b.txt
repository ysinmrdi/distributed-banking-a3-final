Shard B crash + managed failover. Extract this archive into the folder that CONTAINS distributed-banking-a3, merging with the existing project. Only ops/ new files are installed.

Run from the project root:
  .\ops\15-primary-crash-failover-b.ps1

Precondition: no ongoing banking write/load test, one writable primary, one synchronous standby, no pending PostgreSQL prepared transactions.

The script stops PostgreSQL abruptly, fences the old StatefulSet (replicas=0) and verifies Pod deletion BEFORE promotion; then it promotes standby, rebuilds a new synchronous replica and updates k8s/02-db-b.yaml.

DO NOT scale the original primary back up or apply old database manifests. The original primary's PVC is deliberately retained, not rejoined.

This demonstrates a managed failover after a crash, NOT fully automatic failover.
