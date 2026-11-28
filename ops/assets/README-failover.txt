Shard A controlled primary failover procedure

Run ops/08-primary-failover-a.ps1 only after checking no prepared transactions.
The script fences shard-a-primary-0 by scaling its StatefulSet to zero, promotes shard-a-standby-0, creates shard-a-rebuilt-0 as a fresh synchronous streaming replica, verifies balances and replication, and then switches shard-a-db Service to the promoted primary. It updates k8s/02-db-a.yaml to match the running cluster, so subsequent kubectl apply -f k8s does not accidentally restart the old primary.

Old primary data PVC is retained but the old primary stays OFF. Never scale it up without reinitializing it as a standby. The script intentionally does not delete the old PVC or edit any balances.

For a completely fresh cluster with empty PVs, before installing restore k8s/02-db-a.yaml from ops/assets/02-db-a.initial.yaml. Do NOT restore it against the existing failed-over cluster; this would risk split brain.

For demonstration, scaling the primary to zero simulates an orderly primary outage with explicit fencing; it is not the same as an abrupt VM or disk failure. No bonus failure scenarios are implemented.
