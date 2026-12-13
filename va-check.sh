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
#   # dnf upgrade and reboot stay manual
#   ./va-check.sh post ~/patch-gate/<directory printed by pre>
#   ./va-check.sh resume
# HAProxy prepare and resume also take the directory printed by pre.

set -u -o pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$ROOT/lib.sh"
# shellcheck source=checks/host.sh
source "$ROOT/checks/host.sh"

SHOW_USAGE=false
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
  $scr prepare [pre-artifact-directory] [--role NAME] [--node NODE]
  $scr backup [--role NAME]
  $scr post <pre-artifact-directory> [--role NAME]
  $scr resume [pre-artifact-directory] [--role NAME] [--node NODE]
  $scr --help

Commands:
  pre             record host and role health, then print the artifact path
  prepare         move work off this host before the manual dnf and reboot
                  Kubernetes: from a master, cordon and drain the named node.
                  Workload recovery is checked manually. A master
                  node is snapshotted first, and etcd leadership moves off it
                  Redis: fail over when this node is a cluster master
                  HAProxy: mask keepalived and haproxy when this host holds a VIP
  backup          write recovery copies for installed roles that define one
                  GitLab writes the registry dump, the config tar, and the
                  application tar. pre does not write those copies
  post            compare the host with a pre artifact after your reboot
  resume          uncordon a Ready Kubernetes node, or unmask haproxy and keepalived
                  Redis is left on the role it has after reboot

The script does not run dnf and does not reboot.
HAProxy prepare and resume require the pre artifact directory.
VIP ports come from the captured HAProxy listeners. For this client's MinIO HA
setup, a captured VIP listener on port 9000 is checked as HTTPS MinIO with curl -k.
VIP checks run from this host; peer services and unique ownership are not verified.
prepare does not fail a Redis replica back. A Kubernetes master is drained
only after its etcd snapshot, and only while no other master is cordoned.
Kubernetes prepare saves pod inventories before and after drain. Exit 0
confirms the drain completed; review workloads and required infrastructure
checks before dnf or reboot. Drain permits emptyDir deletion; review volumes first.
sudo is NOEXEC on these servers. Role commands call one binary at a time.
The GitLab backup command sudo's the omnibus gitlab-backup and gitlab-ctl
programs. Those are the commands that write the three archives.

Options:
  --role NAME     run only this role. pre and post still run the host checks
                  (repeat the flag for a second role)
  --node NODE     Kubernetes node to cordon or uncordon. Run this on a master.
  --help          show this help

Examples:
  $scr pre
  $scr pre --role kafka
  $scr prepare
  $scr prepare --node worker-1.example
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
		--role)
			shift
			[[ $# -gt 0 ]] || die "--role needs a name"
			ONLY_ROLES="${ONLY_ROLES} $1"
			shift
			;;
		--node)
			shift
			[[ $# -gt 0 ]] || die "--node needs a node name"
			[[ "$1" =~ ^[A-Za-z0-9._-]+$ ]] || die "--node has an unexpected character"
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
	local name="$1"
	[[ -z "${ONLY_ROLES// /}" ]] && return 0
	case " ${ONLY_ROLES} " in
	*" ${name} "*) return 0 ;;
	*) return 1 ;;
	esac
}

load_roles() {
	local f base
	for f in "$ROOT"/checks/*.sh; do
		base="$(basename "$f")"
		[[ "$base" == "host.sh" ]] && continue
		# shellcheck source=/dev/null
		source "$f"
	done
}

run_roles() {
	local phase="$1"
	local f base fn
	for f in "$ROOT"/checks/*.sh; do
		base="$(basename "$f" .sh)"
		[[ "$base" == "host" ]] && continue
		fn="${base}_matches"
		if ! declare -F "$fn" >/dev/null; then
			note_review "$base has no ${base}_matches function"
			continue
		fi
		want_role "$base" || continue
		if "$fn"; then
			header "Role $base"
			if [[ "$phase" == "pre" ]]; then
				"${base}_pre"
			else
				"${base}_post"
			fi
		elif [[ -n "${ONLY_ROLES// /}" ]]; then
			note_block "$base was requested but is not present on this host"
		fi
	done
}

# Roles with no function for this action stay quiet. A requested missing role blocks.
# backup with no match is a review. prepare and resume with no match pass,
# because Kafka, Consul, and Vault have nothing to move.
run_role_action() {
	local action="$1"
	local quiet_pass="$2"
	local f base fn ran=0
	for f in "$ROOT"/checks/*.sh; do
		base="$(basename "$f" .sh)"
		[[ "$base" == "host" ]] && continue
		fn="${base}_matches"
		declare -F "$fn" >/dev/null || continue
		declare -F "${base}_${action}" >/dev/null || continue
		want_role "$base" || continue
		if "$fn"; then
			header "Role $base $action"
			"${base}_${action}"
			ran=1
		elif [[ -n "${ONLY_ROLES// /}" ]]; then
			note_block "$base was requested but is not present on this host"
			ran=1
		fi
	done
	if [[ "$ran" -eq 0 ]]; then
		if [[ "$quiet_pass" == "pass" ]]; then
			note_pass "no installed role needs $action on this host"
		else
			note_review "no installed role has a $action command on this host"
		fi
	fi
}

begin_pre() {
	local host stamp
	host="$(hostname -s)"
	stamp="$(date -u +%Y%m%dT%H%M%SZ)"
	ARTIFACT_DIR="$VA_ROOT/${host}-${stamp}"
	mkdir -p "$ARTIFACT_DIR"
	printf '%s\n' "pre" >"$ARTIFACT_DIR/phase"
	date -u +%Y-%m-%dT%H:%M:%SZ >"$ARTIFACT_DIR/started-at"
	: >"$ARTIFACT_DIR/results.tsv"
}

begin_stamp() {
	local phase="$1" host stamp
	if [[ -n "${2:-}" ]]; then
		[[ -d "$2" ]] || die "pre artifact directory not found: $2"
		PRE_DIR="$(cd "$2" && pwd)"
	fi
	host="$(hostname -s)"
	stamp="$(date -u +%Y%m%dT%H%M%SZ)"
	ARTIFACT_DIR="$VA_ROOT/${host}-${phase}-${stamp}"
	mkdir -p "$ARTIFACT_DIR"
	printf '%s\n' "$phase" >"$ARTIFACT_DIR/phase"
	date -u +%Y-%m-%dT%H:%M:%SZ >"$ARTIFACT_DIR/started-at"
	: >"$ARTIFACT_DIR/results.tsv"
	if [[ -n "$PRE_DIR" ]]; then
		printf '%s\n' "$PRE_DIR" >"$ARTIFACT_DIR/pre-artifact"
	fi
	if [[ -n "$TARGET_NODE" ]]; then
		printf '%s\n' "$TARGET_NODE" >"$ARTIFACT_DIR/target-node.txt"
	fi
}

begin_post() {
	local pre_arg="$1" host stamp
	[[ -d "$pre_arg" ]] || die "pre artifact directory not found: $pre_arg"
	PRE_DIR="$(cd "$pre_arg" && pwd)"
	[[ -f "$PRE_DIR/boot_id" ]] || die "pre artifact is missing boot_id: $PRE_DIR"
	host="$(hostname -s)"
	stamp="$(date -u +%Y%m%dT%H%M%SZ)"
	ARTIFACT_DIR="$VA_ROOT/${host}-post-${stamp}"
	mkdir -p "$ARTIFACT_DIR"
	printf '%s\n' "post" >"$ARTIFACT_DIR/phase"
	printf '%s\n' "$PRE_DIR" >"$ARTIFACT_DIR/pre-artifact"
	date -u +%Y-%m-%dT%H:%M:%SZ >"$ARTIFACT_DIR/started-at"
	: >"$ARTIFACT_DIR/results.tsv"
}

print_banner() {
	header "PATCH-GATE | $VA_PHASE"
	printf '  Host      %s\n' "$(hostname -s)"
	printf '  Artifact  %s\n' "$ARTIFACT_DIR"
	if [[ -n "$PRE_DIR" ]]; then
		printf '  Baseline  %s\n' "$PRE_DIR"
	fi
	if [[ -n "${ONLY_ROLES// /}" ]]; then
		printf '  Roles     %s\n' "${ONLY_ROLES# }"
	fi
	if [[ -n "$TARGET_NODE" ]]; then
		printf '  Node      %s\n' "$TARGET_NODE"
	fi
}

cmd_pre() {
	VA_PHASE="pre"
	begin_pre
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
	begin_post "$pre_arg"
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
	umask 077
	case "$cmd" in
	pre) cmd_pre ;;
	prepare) cmd_prepare "${REMAINING[0]:-}" ;;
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
