#!/usr/bin/env bash
# Exercise rollback without touching host services or using real sudo.
set -eu -o pipefail
cd "$(dirname "$0")/.."
source lib.sh
source checks/k8s.sh
source checks/k8s-containerd.bash

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
bin="$tmp/bin"
stage="$tmp/stage"
mkdir "$bin" "$stage"
files=(containerd containerd-shim-runc-v2 ctr)
previous=2.0.5

sleep() { :; }

# A successful stop on an already failed unit can leave ActiveState=failed.
# shellcheck disable=SC2032 # The sudo stub below dispatches to this function.
systemctl() {
	local unit="${!#}"
	case "$1" in
	show)
		unit="$2"
		case "$4" in
		ActiveState) echo "${!unit}" ;;
		MainPID) echo "$pid" ;;
		*) return 1 ;;
		esac
		;;
	stop) [[ "${!unit}" != active ]] || printf -v "$unit" inactive ;;
	reset-failed) printf -v "$unit" inactive ;;
	start)
		[[ "${!unit}" == inactive ]] || return 1
		printf -v "$unit" active
		;;
	is-active) [[ "${!unit}" == active ]] ;;
	*) return 1 ;;
	esac
}

sudo() {
	case "$1" in
	systemctl)
		shift
		systemctl "$@"
		;;
	mv)
		[[ "$2" == -fT && "$3" == "$stage/"* && "$4" == "$bin/"* ]] || return 1
		mv -f "$3" "$4"
		;;
	"$bin/ctr") printf 'Server:\n  Version: v%s\n' "$previous" ;;
	"$bin/crictl")
		case "${!#}" in
		version) printf 'RuntimeName: containerd\nRuntimeVersion: v%s\n' "$previous" ;;
		info) printf '{"runtimeReady": true, "networkReady": %s}\n' "$network" ;;
		*) return 1 ;;
		esac
		;;
	*) return 1 ;;
	esac
}

for scenario in failed-unit missing-artifacts network-down live-process; do
	echo "Rollback test: $scenario"
	containerd=failed kubelet=inactive pid=0 network=true
	recovery=restore
	ARTIFACT_DIR="$tmp"
	case "$scenario" in
	missing-artifacts)
		containerd=inactive
		ARTIFACT_DIR="$tmp/missing"
		;;
	network-down) network=false ;;
	live-process) pid=42 ;;
	esac
	for file in "${files[@]}"; do
		echo old >"$stage/$file.old"
		echo new >"$bin/$file"
	done
	rc=0
	containerd_rollback || rc=$?
	if [[ "$scenario" == live-process ]]; then
		[[ "$rc" != 0 ]]
		expected=new
	else
		[[ "$containerd" == active && "$kubelet" == active ]]
		if [[ "$scenario" == network-down ]]; then
			[[ "$rc" != 0 ]]
		else
			[[ "$rc" == 0 ]]
		fi
		expected=old
	fi
	for file in "${files[@]}"; do
		[[ "$(<"$bin/$file")" == "$expected" ]]
	done
done
