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
artifact.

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
| HAProxy | Mask keepalived, then haproxy, when this host holds the VIP | Unmask haproxy, then keepalived | |
| GitLab | | | Registry dump, config tar, application tar |
| Kafka, Consul, Vault, MinIO, Elasticsearch, Kong, NFS, nginx, Nexus, monitor, runners | Health checks only | | |

For Kubernetes `prepare --node`, exit 0 confirms that cordon and drain completed
and the evidence was saved. Workload recovery, critical-service checks and HAProxy
maintenance remain manual. Pod inventories are saved before and after drain in
text and JSON, alongside the drain log and exit codes. Missing pod inventories
produce a review (exit 1); lookup, drain, logging or etcd safeguard failures block
(exit 2).

Drain respects PodDisruptionBudgets and uses `--delete-emptydir-data`; review
those volumes first. PDB changes and restoration remain manual. There is no
automatic workload-recovery wait or persistent hold file.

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
