# patch-gate

Host checks for a manual `dnf` upgrade and reboot. The command on the server
is `va-check.sh`. It records health, moves work off a node when the role needs
that, and compares the host after reboot.

The script does not run `dnf` and does not reboot. Where `sudo` is `NOEXEC`, a
role command may `sudo` one allowed binary. It may not start a shell.

## Commands

```sh
./va-check.sh pre
./va-check.sh prepare
./va-check.sh backup
# dnf upgrade and reboot stay manual
./va-check.sh post ~/patch-gate/<directory printed by pre>
./va-check.sh resume
```

Exit 0 is a pass. Exit 1 needs review. Exit 2 is a block. Exit 2 from
`prepare` means do not start `dnf`.

`pre` stays read-only. `prepare` and `resume` are the graceful steps.
`backup` writes recovery copies. `post` compares the host with the `pre`
artifact. For HAProxy, both `prepare` and `resume` take that pre artifact
directory; see the HAProxy sequence below.

Run a fresh `pre` before patching with this version. It saves the matched roles
in `roles.txt`. Automatic `post` requires a pre directory from this host and
blocks if a previously checked role disappears, including lost NFS exports or
a missing role script. Use `post <directory> --role NAME` to check the host and
only the selected pre role.

With a supplied pre directory, `prepare` checks the required host files and
rejects missing, unreadable or blocked results. Inspect any `REVIEW` findings
before proceeding. A previous `BLOCK` does not prevent `resume`. Automatic
`prepare` and `resume` block before changing services if a recorded HAProxy,
Kubernetes or Redis role is missing. HAProxy `resume` still accepts an older
pre directory without `roles.txt` when the HAProxy baseline is intact.

## What to copy

Copy `va-check.sh`, `lib.sh`, `checks/host.sh`, and the role file for each
role installed on that server. Copying the whole `checks` directory is safe.
A role runs only when its unit or process is present.

Run `./va-check.sh --help` for `--role`, `--node`, and the per-role prepare
rules.

## Prepare, resume, and backup

| Role | prepare | resume | backup |
| --- | --- | --- | --- |
| Kubernetes worker | From a master, cordon and drain `--node`; save pod inventories for manual review | Uncordon when the node is Ready | |
| Kubernetes master | Snapshot etcd, move leadership if this member leads, then the same drain | Uncordon when the node is Ready | The snapshot is part of prepare and is not restored |
| Redis | `CLUSTER FAILOVER` to this node's replica when this node is a master | Leave the role where it is | |
| HAProxy | Check VIP availability, mask keepalived then haproxy when this host owns the VIP, and recheck availability | Validate configuration, unmask haproxy then keepalived, and compare listeners with the pre artifact | |
| GitLab | | | Registry dump, config tar, application tar |
| Kafka, Consul, Vault, MinIO, Elasticsearch, Kong, NFS, nginx, Nexus, monitor, runners | Health checks only | | |

Explicitly requesting an unknown role or an unsupported action blocks before
any service changes.

Redis requires a readable `/etc/redis/redis.conf` with an explicit
`cluster-enabled yes` or `cluster-enabled no`. For Redis Cluster, `pre` and
`prepare` check the current primary's write policy and the failover target's
policy before promotion. The same Redis credentials must allow `INFO replication`
and `CONFIG GET` for `min-replicas-to-write` and `min-replicas-max-lag` on both
nodes. Redis reports how many replicas meet the current primary's lag limit.
An unknown policy or too few qualifying replicas blocks maintenance by default.
Replicas must report `master_link_status:up` and `master_sync_in_progress:0`.
After failover, `prepare` waits for both and rechecks the new primary.

If the maintenance plan explicitly allows Redis write interruptions, use
`--allow-redis-write-downtime` on both a fresh `pre` and `prepare`. When the
replica count is exactly at the required minimum, taking one offline triggers
`REVIEW` (exit 1) instead of `BLOCK`. An existing shortfall, an unknown policy
and other blockers still stop maintenance. Redis settings stay unchanged.

```sh
./va-check.sh pre --allow-redis-write-downtime
# Review the findings and set PRE to this run's artifact directory.
./va-check.sh prepare "${PRE:?Set PRE first}" --role redis --allow-redis-write-downtime
```

Pause affected writers before `prepare`, which can trigger failover. Verify
replication and application writes after recovery before moving to the next host.

Redis `pre`, `prepare` and `post` report AOF and scheduled RDB snapshot status.
On a primary, `pre` and `prepare` also check the selected replica using
`INFO persistence` and `CONFIG GET save`. A persistence failure blocks failover.
Disabled persistence or an unreadable snapshot schedule needs review.
`post` also flags AOF being turned off since `pre`, even if RDB snapshots
remain enabled. Verify off-host backups separately.

Kubernetes `prepare` and `resume` require `--node` and run from a master.
Giving `--node` selects only Kubernetes. For `prepare --node`, exit 0 confirms
that cordon and drain completed and the evidence was saved.
Workload recovery, critical-service checks and HAProxy
maintenance remain manual. Pod inventories are saved before and after drain in
text and JSON, alongside the drain log and exit codes. Missing pod inventories
produce a review (exit 1); lookup, drain, logging or etcd safeguard failures block
(exit 2).

Drain respects PodDisruptionBudgets and uses `--delete-emptydir-data`; review
those volumes first. PDB changes and restoration remain manual. There is no
automatic workload-recovery wait or persistent hold file.

## HAProxy and Keepalived checks

No port or URL environment settings are needed. `pre` reads IPv4 VIPs from
Keepalived and captures the actual HAProxy listeners. For each VIP, TCP ports
come from HAProxy's IPv4 wildcard or matching VIP bindings. Loopback and other
address-specific bindings are retained for local recovery checks.

```sh
./va-check.sh pre
# Replace this with the directory printed by pre.
pre_artifact='/path/printed/by/pre'
./va-check.sh prepare "$pre_artifact" --role haproxy
# Run dnf and reboot manually, then restore pre_artifact to the same path.
./va-check.sh post "$pre_artifact"
./va-check.sh resume "$pre_artifact" --role haproxy
```

`prepare`, `post` and `resume` use that original pre directory. They do not
rediscover expected ports from a stopped HAProxy process. A missing baseline or
changed VIP list blocks. If `pre` recorded Keepalived, the unit must still be
detectable during `prepare`, `post` and `resume`. A masked unit counts as present.
If the local address lookup fails, `prepare` stops. If Keepalived was already
masked when the lookup failed, verify VIP ownership before running `resume`.
During a masked `post`, only the captured HAProxy sockets
are deferred from the host comparison; unrelated missing listeners still block.
`resume` validates configuration before starting services and checks every original
HAProxy listener has returned, including ports above 30000. A masked `post` pass
is an intermediate result; recovery is pending `resume`.

For this client's confirmed MinIO HA setup, a captured VIP listener on port 9000
produces `https://<VIP>:9000`. The script checks `live`, `cluster` and `cluster/read`
with `curl -k`, requiring HTTP 200 and successful requests within 15 seconds each.
Certificate verification is skipped. This uses the confirmed HTTPS/9000 convention;
it is not automatic protocol or application identification. If port 9000 is absent
from the captured VIP ports, MinIO probes are explicitly reported as skipped.

The known FELog1 `30080` gap is included when captured on MinIOHA1. If that port
fails through the VIP after handover, prepare blocks and maintenance must stop;
there is no automatic exclusion or rollback for an availability failure.

Configuration checks use the confirmed paths: HAProxy loads both
`/etc/haproxy/haproxy.cfg` and `/etc/haproxy/conf.d`; Keepalived uses
`/etc/keepalived/keepalived.conf`. Native configuration errors block, except the
known findings: exit 5 with only the authentication-truncation message, or exit 6
with the script-security message and at most one authentication-truncation message.
These are reported as REVIEW (exit 1 when nothing blocks). The native output and
exit code are retained; additional diagnostics or other failure codes block.
The main Keepalived configuration is
checksummed in `pre` and must remain unchanged in subsequent phases. Runtime
checks still require the expected service state, listeners and VIP availability.
Independent read-only checks continue after configuration failures, but unresolved
blocks prevent `prepare` or `resume` from changing services. VIP discovery supports
IPv4 entries in multiline `virtual_ipaddress` blocks in that file; it does not
resolve includes or custom configuration paths. Configuration is validated once per phase, before
health checks or service changes. This records the existing exception and does not
remediate script security. Review the pre result before running prepare.

This host probes every captured VIP port, even after a failure. Each port gets
up to three attempts of at most five seconds each, with one second between attempts.
TCP results use one combined log, and MinIO results and errors use another.
The probes establish connection acceptance from
this host, not client-network reachability, peer service state or unique VIP
ownership. Either host may own the VIP after recovery. No peer SSH is required.
Run a fresh `pre` with this version before maintenance. HA configuration/boot
backups remain a separate step.

## Checks

Role files and the units that select them are listed in
[checks/README.md](checks/README.md).

## Development

`make lint` runs [shellcheck](https://www.shellcheck.net/) and
[shfmt](https://github.com/mvdan/sh). Both binaries are pinned in
`hack/tools.sh` and installed into `tmp/bin`, which is not committed.
`.shellcheckrc` turns off SC2024 because a `sudo` redirect stays in this
shell. The artifact is owned by the operator, and `sudo tee` is not allowed.

```sh
make tools
make lint
make fmt    # rewrite scripts with shfmt
```

Pull requests and pushes to `main` run the same `make lint` job.
