# patch-gate

Check Linux hosts and services before and after a `dnf` upgrade.
Patch **one host at a time**.

## Before patching

Copy `va-check.sh`, `lib.sh` and the full `checks/` directory to `~/patch-gate/`.
Use Bash and your usual login account with `sudo` access.

```bash
cd "$HOME/patch-gate"
./va-check.sh pre
```

`pre` records a baseline without changing services. Save the full **Artifact**
path and paste it at the prompt below.

```bash
read -r -p 'Pre artifact path > ' PRE
```

Check `roles.txt` for missing [roles](docs/README.md#role-detection).
Each run saves its findings in `results.tsv`.

| Exit | Result | Action |
| --- | --- | --- |
| 0 | PASS | Continue. |
| 1 | REVIEW | Confirm the impact is acceptable before proceeding. |
| 2 | BLOCK | Stop. Resolve the failure before patching or moving to another host. |

Complete the pre-upgrade steps for each matching role.

- [Redis failover](docs/README.md#redis-cluster)
- [Kubernetes drain and optional containerd upgrade](docs/README.md#kubernetes)
- [HAProxy handover](docs/README.md#haproxy-and-keepalived)
- [GitLab backup](docs/README.md#gitlab)

Other roles run health checks only. Run `dnf` and reboot manually.

## After reboot

Reconnect to the same host. Set `PRE` to the original artifact path again.

```bash
cd "$HOME/patch-gate"
./va-check.sh post "$PRE"
```

By default, `post` blocks if the boot ID is unchanged or a baseline role is missing.
Run the applicable [recovery steps](docs/README.md) and verify application health
before moving to the next host.

## Development

`make tools` installs ShellCheck and shfmt. `make lint` runs both checks.
`make fmt` formats the scripts. Run `bash hack/test-containerd.sh` to test
readiness and rollback without touching host services.
