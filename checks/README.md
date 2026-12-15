# checks

`va-check.sh` always runs `host.sh`, then one file here for each role that is
installed on the server. A role matches its systemd unit or, for NFS, a real
export. Asking for a role that is not installed blocks.

| File | Role | Matches |
| --- | --- | --- |
| `host.sh` | Host | Always |
| `k8s.sh` | Kubernetes | `kubelet.service` is loaded |
| `redis.sh` | Redis | a `redis*` unit, or `/etc/redis/redis.conf` |
| `kafka.sh` | Kafka KRaft | `kafka.service` is loaded |
| `haproxy.sh` | HAProxy and keepalived | `haproxy.service` is present, including when masked |
| `gitlab.sh` | GitLab | `gitlab-runsvdir.service` is loaded, or `/opt/gitlab/service` exists |
| `vault.sh` | Vault | `vault.service` is loaded, or a Vault container is listed |
| `consul.sh` | Consul | `consul.service` is loaded |
| `minio.sh` | MinIO | `minio.service` is loaded |
| `elastic.sh` | Elasticsearch | an Elasticsearch, Graylog, or Mongo container is listed |
| `kong.sh` | Kong | `kong-enterprise-edition.service` or `kong.service` is loaded |
| `nfs.sh` | NFS server | `exportfs` shows an export |
| `nginx.sh` | nginx | `nginx.service` is loaded |
| `nexus.sh` | Nexus Repository | a `nexus*` unit is listed, or `/opt/sonatype/nexus` exists |
| `postgres.sh` | PostgreSQL | a `postgresql*` unit is listed |
| `monitor.sh` | Monitor | a Prometheus or Grafana container is listed |
| `runner.sh` | GitLab Runner | `gitlab-runner.service` is loaded |

A combined host needs every matching file. A host that exports filesystems
also needs `nfs.sh`.

`prepare`, `resume`, and `backup` run only in the files that define them.
The other files are health checks. See the root
[README](../README.md) for which roles move work.

Consul `pre` requires healthy Autopilot status and failure tolerance of at least one.
Kafka `pre` blocks if partitions are already unavailable, under-replicated or
below minimum ISR. Failed queries and an empty full partition listing also block.
Confirm the client can describe all expected topics and their configs, since
ACLs can hide individual topics.

If stopping this broker would drop partitions below minimum ISR, `pre` reports
`REVIEW`. Single-copy partitions on this broker will be unavailable during the
restart. Check `kafka-at-risk.txt` and proceed only if the maintenance window
allows the interruption.

HAProxy/Keepalived derives VIP ports from captured HAProxy listeners and uses
HTTPS/9000 for this client's MinIO health checks. Its `prepare` and `resume`
commands take the pre artifact directory. See the root
[README](../README.md#haproxy-and-keepalived-checks) for phase behavior.
