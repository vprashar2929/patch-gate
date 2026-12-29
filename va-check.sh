#!/usr/bin/env bash
# Pre and post checks for a manual dnf upgrade and reboot.
# backup writes recovery copies. prepare and resume move work off a node
# before that manual dnf and reboot, then put it back where the role allows.
# pre stays read-only. GitLab is the role that has a backup.
# Copy this file, lib.sh, checks/host.sh, and the role files for the
# server you are patching.
#
#   ./va-check.sh pre
#   ./va-check.sh prepare
#   ./va-check.sh backup
#   ./va-check.sh upgrade-containerd --node worker-1 --confirm-drained
#   # dnf upgrade and reboot stay manual
#   ./va-check.sh post ~/patch-gate/<directory printed by pre>
#   ./va-check.sh resume
# HAProxy and GitLab prepare and resume take the directory printed by pre.

set -u -o pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$ROOT/lib.sh" || exit 2
# shellcheck source=checks/host.sh
source "$ROOT/checks/host.sh" || exit 2

SHOW_USAGE=false
ALLOW_REDIS_WRITE_DOWNTIME=false
DELETE_EMPTYDIR_DATA=false
CONFIRM_DRAINED=false
CONTAINERD_VERSION=2.0.12
ONLY_ROLES=""
TARGET_NODE=""
VA_ROOT="${VA_ROOT:-$HOME/patch-gate}"

die() {
	err "$*"
	exit 2
}

cmd_help() {
	local scr
	scr="$(basename "$0")"
	cat <<EOF
Usage:
  $scr pre [--role NAME]
  $scr prepare [pre-artifact-directory] [--role NAME] [--allow-redis-write-downtime]
  $scr prepare --node NODE [--delete-emptydir-data]
  $scr upgrade-containerd --node NODE --confirm-drained [archive.tar.gz]
  $scr backup [--role NAME]
  $scr post <pre-artifact-directory> [--role NAME]
  $scr resume [pre-artifact-directory] [--role NAME] [--node NODE]
  $scr --help

Commands:
  pre             record host and role health, then print the artifact path
  prepare         move work off this host before the manual dnf and reboot
                  Kubernetes: from a master, cordon and drain the named node,
                  then check cluster recovery. For a master, snapshot etcd
                  and move leadership first if needed
                  Redis: fail over when this node is a cluster master
                  HAProxy: mask keepalived and haproxy when this host holds a VIP
                  GitLab: check Sidekiq and stop local application services
                  before backup. Pause runners and external writes first
  upgrade-containerd
                  on the drained node, back up and replace the standalone
                  Linux amd64 runtime with $CONTAINERD_VERSION, then verify both services
                  Default archive: ~/containerd-$CONTAINERD_VERSION-linux-amd64.tar.gz
                  Keep the trusted .sha256sum file beside the archive.
  backup          write recovery copies for installed roles that define one
                  GitLab writes the registry dump, the config tar, and the
                  application tar. pre does not write those copies
  post            compare with a pre artifact from this host, including roles.txt
  resume          check Kubernetes node conditions, uncordon and verify recovery,
                  or unmask haproxy and keepalived
                  Redis is left on the role it has after reboot
                  GitLab: start application services and wait for readiness
                  after the GitLab upgrade, before OS patching

The script does not run dnf and does not reboot.
HAProxy prepare and resume require the pre artifact directory.
GitLab prepare and resume require the pre artifact directory and --role gitlab.
VIP ports come from the captured HAProxy listeners. For this client's MinIO HA
setup, a captured VIP listener on port 9000 is checked as HTTPS MinIO with curl -k.
VIP checks run from this host; peer services and unique ownership are not verified.
prepare does not fail a Redis replica back. A Kubernetes master is drained
only after its etcd snapshot, and only while no other master is cordoned.
Kubernetes prepare saves pod inventories and checks that the target stays
cordoned and drained. Resume checks DaemonSet pods on the target. Both check
node readiness, Pending pods and Deployment availability cluster-wide.
Verify critical services separately.
sudo is NOEXEC on these servers. Role commands call one binary at a time.
The GitLab backup command sudo's the omnibus gitlab-backup and gitlab-ctl
programs. Those are the commands that write the three archives.

Options:
  --role NAME     run only this role. pre and post still run the host checks
                  (repeat the flag for a second role)
  --node NODE     select only k8s. Run prepare and resume on a master.
                  Run upgrade-containerd on the target itself.
  --confirm-drained
                  Only with upgrade-containerd. Confirm a successful drain and
                  workload recovery. Workers cannot verify this via admin.conf.
  --delete-emptydir-data
                  Only with prepare --node. Allow drain to discard emptyDir
                  data for all evicted pods on the node after review.
  --allow-redis-write-downtime
                  For prepare only. Acknowledge an approved Redis write
                  interruption. Existing replica shortages still block.
  --help          show this help

Examples:
  $scr pre
  $scr pre --role kafka
  $scr prepare
  $scr prepare --node worker-1.example
  $scr upgrade-containerd --node worker-1.example --confirm-drained
  $scr prepare --node master-1.example
  $scr backup
  $scr post ~/patch-gate/kafka1-20261206T180000Z
  $scr prepare ~/patch-gate/minioha1-20261206T180000Z --role haproxy
  $scr resume ~/patch-gate/minioha1-20261206T180000Z --role haproxy
  $scr resume --node worker-1.example

Copy onto a Kafka server:
  va-check.sh  lib.sh  checks/host.sh  checks/kafka.sh

A combined host needs every role file that is installed there.
Copying the whole checks directory is safe: a role runs only when its
unit or process is present.
EOF
}

parse_args() {
	REMAINING=()
	while [[ $# -gt 0 ]]; do
		case "$1" in
		-h | --help)
			SHOW_USAGE=true
			shift
			;;
		--allow-redis-write-downtime)
			ALLOW_REDIS_WRITE_DOWNTIME=true
			shift
			;;
		--delete-emptydir-data)
			DELETE_EMPTYDIR_DATA=true
			shift
			;;
		--confirm-drained)
			CONFIRM_DRAINED=true
			shift
			;;
		--role)
			shift
			[[ $# -gt 0 ]] || die "--role needs a name"
			[[ "$1" =~ ^[a-z0-9_]+$ && "$1" != host && -f "$ROOT/checks/$1.sh" ]] ||
				die "unknown role or missing role file: $1"
			ONLY_ROLES="${ONLY_ROLES:+$ONLY_ROLES }$1"
			shift
			;;
		--node)
			shift
			[[ $# -gt 0 ]] || die "--node needs a node name"
			[[ -z "$TARGET_NODE" ]] || die "specify --node only once"
			[[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid --node name"
			TARGET_NODE="$1"
			shift
			;;
		--)
			shift
			while [[ $# -gt 0 ]]; do
				REMAINING+=("$1")
				shift
			done
			;;
		-*)
			die "unknown option: $1"
			;;
		*)
			REMAINING+=("$1")
			shift
			;;
		esac
	done
}

want_role() {
	[[ -z "$ONLY_ROLES" || " $ONLY_ROLES " == *" $1 "* ]]
}

load_roles() {
	local f base
	for f in "$ROOT"/checks/*.sh; do
		base="$(basename "$f")"
		[[ "$base" == "host.sh" ]] && continue
		# shellcheck source=/dev/null
		source "$f" || die "cannot load $f"
	done
}

run_roles() {
	local phase="$1"
	local f base fn matched=(host)
	for f in "$ROOT"/checks/*.sh; do
		base="$(basename "$f" .sh)"
		[[ "$base" == "host" ]] && continue
		want_role "$base" || continue
		if [[ "$phase" == post && -n "$ONLY_ROLES" ]] && ! grep -Fxq "$base" "$PRE_DIR/roles.txt"; then
			note_block "$base was not checked during pre"
			continue
		fi
		fn="${base}_matches"
		if ! declare -F "$fn" >/dev/null || ! declare -F "${base}_${phase}" >/dev/null; then
			note_block "incomplete role file: $f"
			continue
		fi
		if "$fn"; then
			matched+=("$base")
			header "Role $base"
			"${base}_${phase}"
		elif [[ -n "$ONLY_ROLES" ]]; then
			note_block "$base was requested but is not present on this host"
		fi
	done
	printf '%s\n' "${matched[@]}" >"$ARTIFACT_DIR/roles.txt" || die "cannot save roles.txt"
	# Explicit --role selections were checked above. Automatic post must also
	# catch roles whose service, exports, containers or script disappeared.
	if [[ "$phase" == post && -z "$ONLY_ROLES" ]]; then
		while IFS= read -r base; do
			grep -Fxq -- "$base" "$ARTIFACT_DIR/roles.txt" ||
				note_block "$base was checked during pre but is missing from post"
		done <"$PRE_DIR/roles.txt"
	fi
}

# Resolve the full selection before the first service change.
run_role_action() {
	local action="$1"
	local quiet_pass="$2"
	local f base fn roles=()
	for f in "$ROOT"/checks/*.sh; do
		base="$(basename "$f" .sh)"
		[[ "$base" == "host" ]] && continue
		want_role "$base" || continue
		if ! declare -F "${base}_${action}" >/dev/null; then
			[[ -z "$ONLY_ROLES" ]] || note_block "$base does not support $action"
			continue
		fi
		fn="${base}_matches"
		declare -F "$fn" >/dev/null || die "incomplete role file: $f"
		if "$fn"; then
			if [[ "$base" == gitlab && "$action" != backup && (-z "$ONLY_ROLES" || -z "$PRE_DIR") ]]; then
				note_block "GitLab $action requires the pre artifact directory and --role gitlab"
			fi
			if [[ "$base" == k8s && -z "$TARGET_NODE" ]]; then
				note_block "Kubernetes requires --node. Run ./va-check.sh $action --node <node> on a master."
			fi
			roles+=("$base")
		elif [[ -n "$ONLY_ROLES" ]]; then
			note_block "$base was requested but is not present on this host"
		fi
	done
	# Automatic maintenance must account for missing units and missing role files.
	if [[ -n "$PRE_DIR" && -z "$ONLY_ROLES" ]]; then
		for base in haproxy k8s redis; do
			[[ " ${roles[*]} " == *" $base "* ]] && continue
			if [[ "$base" == haproxy && -f "$PRE_DIR/haproxy-listeners.txt" ]] ||
				{ [[ -f "$PRE_DIR/roles.txt" ]] && grep -Fxq "$base" "$PRE_DIR/roles.txt"; }; then
				note_block "$base was checked during pre but is missing from $action"
			fi
		done
	fi
	[[ "$CHECK_BLOCK" -eq 0 ]] || return 0
	for base in "${roles[@]}"; do
		header "Role $base $action"
		"${base}_${action}"
		[[ "$CHECK_BLOCK" -eq 0 ]] || return 0
	done
	if [[ "${#roles[@]}" -eq 0 ]]; then
		if [[ "$quiet_pass" == "pass" ]]; then
			note_pass "no installed role needs $action on this host"
		else
			note_review "no installed role has a $action command on this host"
		fi
	fi
}

begin_stamp() {
	local phase="$1" host stamp file
	host="$(hostname -s)" || die "cannot determine hostname"
	if [[ -n "${2:-}" ]]; then
		PRE_DIR="$(cd -- "$2" && pwd)" || die "cannot open pre artifact directory: $2"
		if [[ "$(cat "$PRE_DIR/phase" 2>/dev/null)" != pre ]] ||
			! grep -Fxq "hostname $host" "$PRE_DIR/identity.txt"; then
			die "expected a pre artifact from $host: $PRE_DIR"
		fi
	fi
	# Reject an unusable baseline before maintenance. Allow resume with an older pre.
	if [[ "$phase" == post || ("$phase" == prepare && -n "$PRE_DIR") ]]; then
		for file in boot_id kernel.txt failed-units.txt listeners.txt roles.txt; do
			[[ -f "$PRE_DIR/$file" && -r "$PRE_DIR/$file" ]] ||
				die "missing or unreadable $file in pre artifact: $PRE_DIR"
		done
		[[ -s "$PRE_DIR/boot_id" && -s "$PRE_DIR/kernel.txt" ]] || die "empty boot id or kernel version in pre artifact: $PRE_DIR"
		grep -Fxq host "$PRE_DIR/roles.txt" || die "incomplete roles.txt in pre artifact: $PRE_DIR"
		if [[ "$phase" == prepare ]]; then
			[[ -f "$PRE_DIR/results.tsv" && -s "$PRE_DIR/results.tsv" ]] || die "missing or empty results.tsv in pre artifact: $PRE_DIR"
			awk -F '\t' '$1 != "PASS" && $1 != "REVIEW" { exit 1 }' "$PRE_DIR/results.tsv" ||
				die "pre results contain a BLOCK or are invalid. Resolve the issue and run pre again."
		fi
	fi
	stamp="$(date -u +%Y%m%dT%H%M%SZ)"
	[[ "$phase" == pre ]] || stamp="${phase}-${stamp}"
	ARTIFACT_DIR="$VA_ROOT/${host}-${stamp}"
	if ! mkdir -p "$VA_ROOT" || ! mkdir "$ARTIFACT_DIR" ||
		! printf '%s\n' "$phase" >"$ARTIFACT_DIR/phase" ||
		! date -u +%Y-%m-%dT%H:%M:%SZ >"$ARTIFACT_DIR/started-at" ||
		! : >"$ARTIFACT_DIR/results.tsv"; then
		die "cannot initialize $ARTIFACT_DIR"
	fi
	if [[ -n "$PRE_DIR" ]]; then
		printf '%s\n' "$PRE_DIR" >"$ARTIFACT_DIR/pre-artifact" || die "cannot record pre artifact"
	fi
	if [[ -n "$TARGET_NODE" ]]; then
		printf '%s\n' "$TARGET_NODE" >"$ARTIFACT_DIR/target-node.txt" || die "cannot record target node"
	fi
}

print_banner() {
	header "PATCH-GATE | $VA_PHASE"
	printf '  Host      %s\n' "$(hostname -s)"
	printf '  Artifact  %s\n' "$ARTIFACT_DIR"
	if [[ -n "$PRE_DIR" ]]; then
		printf '  Baseline  %s\n' "$PRE_DIR"
	fi
	if [[ -n "$ONLY_ROLES" ]]; then
		printf '  Roles     %s\n' "$ONLY_ROLES"
	fi
	if [[ -n "$TARGET_NODE" ]]; then
		printf '  Node      %s\n' "$TARGET_NODE"
	fi
}

cmd_pre() {
	VA_PHASE="pre"
	begin_stamp pre
	print_banner
	load_roles
	host_pre
	run_roles pre
	summary_exit
}

cmd_backup() {
	VA_PHASE="backup"
	begin_stamp backup
	print_banner
	load_roles
	run_role_action backup review
	summary_exit
}

cmd_prepare() {
	VA_PHASE="prepare"
	begin_stamp prepare "${1:-}"
	print_banner
	load_roles
	run_role_action prepare pass
	summary_exit
}

cmd_upgrade_containerd() {
	VA_PHASE="upgrade-containerd"
	begin_stamp "$VA_PHASE"
	print_banner
	load_roles
	k8s_upgrade_containerd "$@"
}

cmd_resume() {
	VA_PHASE="resume"
	begin_stamp resume "${1:-}"
	print_banner
	load_roles
	run_role_action resume pass
	summary_exit
}

cmd_post() {
	local pre_arg="${1:-}"
	[[ -n "$pre_arg" ]] || die "post needs the pre artifact directory"
	VA_PHASE="post"
	begin_stamp post "$pre_arg"
	print_banner
	load_roles
	host_post
	run_roles post
	summary_exit
}

cmd_self_test() {
	local tmp pre post blocks reviews
	tmp="$(mktemp -d "${TMPDIR:-/tmp}/va-check-test.XXXXXX")"
	ARTIFACT_DIR="$tmp"
	: >"$ARTIFACT_DIR/results.tsv"
	pre="$tmp/pre-listeners.txt"
	post="$tmp/post-listeners.txt"
	printf '%s\n' "LISTEN 0.0.0.0:22" "LISTEN 0.0.0.0:9093" >"$pre"
	printf '%s\n' "LISTEN 0.0.0.0:22" "LISTEN 0.0.0.0:9094" >"$post"
	compare_line_sets "listeners" "$pre" "$post"
	[[ "$CHECK_BLOCK" -eq 1 ]] || die "self-test expected one blocked listener"
	[[ "$CHECK_REVIEW" -eq 1 ]] || die "self-test expected one review listener"
	blocks="$CHECK_BLOCK"
	reviews="$CHECK_REVIEW"
	printf '%s\n' "LISTEN 0.0.0.0:22" "LISTEN 127.0.0.1:36061" "LISTEN [::]:41889" >"$pre"
	printf '%s\n' "LISTEN 0.0.0.0:22" "LISTEN 127.0.0.1:33027" "LISTEN [::]:35267" >"$post"
	host_service_listeners "$pre" "$tmp/pre-service.txt"
	host_service_listeners "$post" "$tmp/post-service.txt"
	compare_line_sets "service listeners" "$tmp/pre-service.txt" "$tmp/post-service.txt"
	[[ "$CHECK_BLOCK" -eq "$blocks" ]] || die "self-test treated a dynamic listener as missing"
	[[ "$CHECK_REVIEW" -eq "$reviews" ]] || die "self-test treated a dynamic listener as added"
	rm -rf "$tmp"
	echo "  ok    self-test"
}

main() {
	local cmd="${1:-}"
	if [[ -z "$cmd" ]]; then
		cmd_help
		exit 2
	fi
	shift
	parse_args "$@"
	if $SHOW_USAGE; then
		cmd_help
		exit 0
	fi
	if [[ -n "$TARGET_NODE" ]]; then
		[[ "$cmd" == prepare || "$cmd" == resume || "$cmd" == upgrade-containerd ]] ||
			die "--node is only valid for prepare, resume and upgrade-containerd"
		[[ -z "$ONLY_ROLES" || "$ONLY_ROLES" == k8s ]] || die "--node selects only the k8s role"
		[[ -f "$ROOT/checks/k8s.sh" ]] || die "--node requires checks/k8s.sh"
		ONLY_ROLES=k8s
	fi
	if [[ "$cmd" == upgrade-containerd ]]; then
		[[ -n "$TARGET_NODE" ]] || die "upgrade-containerd requires --node for the local node"
		$CONFIRM_DRAINED || die "after drain and workload recovery, rerun with --confirm-drained"
	elif $CONFIRM_DRAINED; then
		die "--confirm-drained is only valid for upgrade-containerd"
	fi
	if $DELETE_EMPTYDIR_DATA; then
		[[ "$cmd" == prepare && -n "$TARGET_NODE" ]] || die "--delete-emptydir-data requires prepare --node"
	fi
	if $ALLOW_REDIS_WRITE_DOWNTIME; then
		[[ "$cmd" == prepare ]] || die "--allow-redis-write-downtime is only valid for prepare"
		want_role redis || die "--allow-redis-write-downtime requires the redis role"
	fi
	[[ "${#REMAINING[@]}" -le 1 ]] || die "too many arguments for $cmd"
	if [[ "$cmd" == pre || "$cmd" == backup ]]; then
		[[ "${#REMAINING[@]}" -eq 0 ]] || die "$cmd takes no positional arguments"
	fi
	umask 077
	case "$cmd" in
	pre) cmd_pre ;;
	prepare) cmd_prepare "${REMAINING[0]:-}" ;;
	upgrade-containerd) cmd_upgrade_containerd "${REMAINING[0]:-}" ;;
	backup) cmd_backup ;;
	post) cmd_post "${REMAINING[0]:-}" ;;
	resume) cmd_resume "${REMAINING[0]:-}" ;;
	self-test) cmd_self_test ;;
	-h | --help) cmd_help ;;
	*)
		err "unknown command: $cmd"
		cmd_help
		exit 2
		;;
	esac
}

main "$@"
