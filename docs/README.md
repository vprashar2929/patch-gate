# Role guide

Start with the [host baseline](../README.md#before-patching). Before retrying
`prepare`, check service state. A REVIEW or BLOCK can follow a service change.

## Role detection

`pre` and `post` check the host and all matching roles by default.
Service names below refer to loaded systemd units unless indicated otherwise.

| Role | Detected by |
| --- | --- |
| [`consul`](#consul) | `consul.service` |
| `elastic` | Elasticsearch, Graylog or MongoDB container |
| [`gitlab`](#gitlab) | `gitlab-runsvdir.service` or `/opt/gitlab/service` |
| [`haproxy`](#haproxy-and-keepalived) | `haproxy.service`, including masked |
| [`k8s`](#kubernetes) | `kubelet.service` |
| [`kafka`](#kafka) | `kafka.service` |
| `kong` | `kong-enterprise-edition.service` or `kong.service` |
| [`minio`](#minio) | `minio.service` |
| `monitor` | Prometheus or Grafana container |
| `nexus` | Listed `nexus*` unit, `/opt/sonatype/nexus` or `/opt/sonatype/nexus3` |
| `nfs` | At least one export from `exportfs -v` |
| `nginx` | `nginx.service` |
| `postgres` | Listed `postgresql*` unit |
| [`redis`](#redis-cluster) | Listed `redis*` unit or `/etc/redis/redis.conf` |
| `runner` | `gitlab-runner.service` |
| `vault` | `vault.service` or Vault container |

Repeat `--role NAME` to select specific roles. A filtered `post` checks the
host and only the selected roles recorded by `pre`.
See `./va-check.sh --help` for all options.

## Redis Cluster

Verify an off-host backup and check the role reported by `pre`.
`/etc/redis/redis.conf` must specify `cluster-enabled yes` or `cluster-enabled no`.
Use credentials that can read `INFO replication`, `INFO persistence` and
`CONFIG GET` for `save`, `min-replicas-to-write` and `min-replicas-max-lag` on both nodes.

- If taking this host offline would violate `min-replicas-to-write`, `pre`
  reports REVIEW and `prepare` blocks. For approved downtime, pause affected
  writers and append `--allow-redis-write-downtime` to `prepare`. The warning remains.
- An existing replica shortage or unknown write policy blocks both commands.

```bash
./va-check.sh prepare "${PRE:?Set PRE first}" --role redis
```

On a primary, `prepare` promotes a replica and waits for the old primary to
synchronize. It skips failover on a replica.

`post` checks that the primary meets its current minimum for healthy replicas.
On a replica, it needs permission to run `CLUSTER NODES` locally and matches
this node's advertised address and port to an online replica on the primary.
On a primary, it requires at least one online replica.

After `post`, run `./va-check.sh resume "$PRE" --role redis`. It checks health without failing back.
Verify replication and application writes.

## Kubernetes

Local readiness checks use `crictl info` with its built-in Go template and
`json` function. If the check cannot confirm both `RuntimeReady` and
`NetworkReady`, `upgrade-containerd` blocks. For `pre` and `post`, an explicit
false value blocks and missing evidence triggers review.

Run `prepare` and `resume` **from a control-plane node**. Set `NODE` to the
target's Kubernetes name.

```bash
./va-check.sh prepare --node "${NODE:?Set NODE first}"
```

`prepare` checks for blockers with `kubectl drain --dry-run=client` before
cordoning or moving etcd leadership. If the check passes, preparation continues
automatically. If `emptyDir` blocks the drain, review the listed pods. Rerun
with `--delete-emptydir-data` only if all evicted pods can lose that data.
The drain still respects PodDisruptionBudgets.

On etcd hosts, `pre` and `post` run `etcdctl endpoint health --cluster` after
the local endpoint passes. A failed or empty cluster check blocks maintenance.
See `etcd-cluster-health.txt` and `etcd-cluster-health.err` for details.
After a successful check, `pre` and `post` display the leader endpoint and
local role for reference. An unknown role or leader leaves the result unchanged.

For a control-plane target, `prepare` checks that no other control-plane node
is cordoned and repeats the cluster health check before taking an etcd
snapshot and transferring leadership if needed.

After draining, `prepare` blocks if the target loses its cordon. It flags
remaining active pods for REVIEW, excluding DaemonSets and static mirror pods.
Verify critical services before patching. A failed drain can leave the target
cordoned. Check the pod inventories and `k8s-drain.log`.

After `post` on the target, run `./va-check.sh resume --node "$NODE"`.
Before uncordoning, `resume` requires `Ready=True` and `False` for memory, disk
and PID pressure. `NetworkUnavailable` must be `False` when reported.
If the node is cordoned again during recovery, `resume` blocks.
It checks DaemonSet pods even on an already schedulable node. An empty result,
an unready pod or a terminating pod triggers REVIEW.

Both commands check node readiness, Pending pods and Deployment availability
cluster-wide. A missing target blocks immediately. Recovery checks retry for
up to three minutes. Outstanding issues and failed queries trigger REVIEW
without reversing the drain or uncordon.

### Upgrade standalone containerd

After a successful drain and workload review, run this **on the drained
node** as your login user before the manual reboot. Use the same node name
as for `prepare`.

```bash
./va-check.sh upgrade-containerd --node worker-1.example --confirm-drained
```

`--confirm-drained` records your confirmation. The command compares the first
DNS label with the local short hostname and checks the cordon when
`/etc/kubernetes/admin.conf` is available. Workers usually lack that file.

This upgrades standalone 2.0.x installs in `/usr/local/bin` to 2.0.12.
Place both files from the [Linux amd64 release](https://github.com/containerd/containerd/releases/tag/v2.0.12)
in your home directory. For another directory, pass the archive path as the last argument.

- `containerd-2.0.12-linux-amd64.tar.gz`
- `containerd-2.0.12-linux-amd64.tar.gz.sha256sum`

Verify the checksum file independently against the approved release before use.
The command trusts that file, checks the archive and compares all three binaries
with the extracted files. Keep both files for repeat runs. A healthy node
already running the exact release skips the backup and restart.

The command backs up the binaries, configuration and unit under `/root`.
It stops kubelet and containerd, replaces `containerd`, `containerd-shim-runc-v2`
and `ctr`, restores SELinux labels, then starts containerd and kubelet.
The artifact records the backup path in `containerd-backup-path.txt` and
the running versions in `after-ctr.txt` and `after-crictl.txt`.

A failed replacement, restart or runtime check triggers recovery. Recovery
restarts both services independently of network readiness and artifact writes.
On BLOCK, keep the node cordoned and verify the running version and service
health before retrying. After reboot, `post` flags the version change for
REVIEW. Confirm the version and node readiness before `resume`.

## HAProxy and Keepalived

Back up configuration and boot files separately. Changes to the Keepalived
configuration or VIP list since `pre` block maintenance.

```bash
./va-check.sh prepare "$PRE" --role haproxy
```

If this host owns a VIP, `prepare` masks Keepalived, waits for the VIP to leave,
then masks HAProxy. The masks survive reboot. A failed handover probe triggers
no rollback. Verify VIP ownership and service state before recovery.

**Run `./va-check.sh resume "$PRE" --role haproxy` even after a passing `post`.**
When both services are masked, `post` defers HAProxy listener checks.
`resume` validates the configuration, restores HAProxy before Keepalived
and checks the original listeners.

- In `keepalived-check.txt`, only `auth_pass` truncation (exit 5) or the script
  security warning with optional truncation (exit 6) qualify for REVIEW.
  Additional diagnostics on these exits block maintenance.
- VIP probes run from the patch target. Check client access separately.
  A captured VIP port `9000` triggers MinIO HTTPS probes with certificate verification disabled.

## GitLab

`pre` and `post` report the installed EE or CE RPM and the running local
PostgreSQL version. Compare them with the approved versions for this host.
They check schema migrations through Workhorse at `/health_check/migrations`.
If the request times out, they retry once. Each attempt has a 30-second limit.
The background migration check queries each distinct local PostgreSQL database
in the package's `database.yml`.

Both phases block on a failed migration health check, unapplied schema
migrations or failed background migrations.
Other unfinished background migrations block `pre` and trigger REVIEW after
reboot. Let them finish before another upgrade. Check `gitlab-migrations.txt`
and `gitlab-background-migrations.txt` for details. If a command fails or its
output is unclear, verify the result manually before proceeding.

`pre` also reports Sidekiq activity without stopping services. Busy or queued
jobs are normal here. Confirm the local GitLab exporter at
`127.0.0.1:9168/sidekiq` monitors the Redis instance used by Sidekiq.
Missing or ambiguous counts trigger REVIEW during `pre` and block `prepare`.

For a **single-node Linux package** installation, pause runners and scheduled
pipelines, then let jobs and uploads finish. Block external writes, including
Git over SSH, HTTP, API and Registry pushes, through the upgrade and reboot.
Use controls that survive service restarts. Check space for the full backup.
The 2 GiB minimum on `/var` may be insufficient.

```bash
./va-check.sh prepare "${PRE:?Set PRE first}" --role gitlab &&
./va-check.sh backup --role gitlab
```

`prepare` checks the baseline and live services, then stops nginx, Workhorse,
KAS, Puma, Registry and Sidekiq. PostgreSQL, Redis and Gitaly must stay up.
It requires fresh, reliable counts of zero busy and queued Sidekiq jobs
before and after shutdown. A failure can leave services stopped. Inspect
`gitlab-sv.txt` and use `resume` to recover before retrying.

`backup` alone never changes service state. Verify all three archives listed
in `gitlab-backup-paths.txt` and their off-host copies. Install the approved
GitLab RPM manually, then restore services **before OS patching**.

```bash
./va-check.sh resume "$PRE" --role gitlab &&
./va-check.sh pre --role gitlab
```

`resume` waits for readiness. Let migrations finish and repeat the GitLab
check if needed. Keep the original `PRE` for `post`. Reopen access and resume
runners only after post-reboot validation.

## Kafka

Confirm the client can see all topics and their configurations.
If stopping this broker would leave too few in-sync replicas, review
`kafka-at-risk.txt` and confirm downtime is approved. Single-copy partitions
on the broker will be unavailable during restart.

## Consul

`pre` requires healthy Autopilot status and a failure tolerance of at least one.

## MinIO

If discovery finds no pool endpoints, `pre` flags local-only checks for review.
A non-200 response from `cluster?maintenance=true` blocks patching even when
`live` returns 200.
