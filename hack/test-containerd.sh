#!/usr/bin/env bash
# Exercise CRI readiness and rollback without touching host services or using real sudo.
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
		[[ "$2" != --runtime-endpoint ]] || shift 2
		case "$2" in
		version) printf 'RuntimeName: containerd\nRuntimeVersion: v%s\n' "$previous" ;;
		info)
			[[ "$3 $4 $5" == "-o go-template --template" ]] || return 1
			printf '%s\n' "$conditions" '{"status":{}}'
			;;
		*) return 1 ;;
		esac
		;;
	*) return 1 ;;
	esac
}

# crictl emits condition pairs followed by the original JSON. Only the JSON
# belongs in the artifact, including when a readiness check fails.
check_readiness() {
	local expected=$1 conditions=$2 output rc=0
	output="$(k8s_crictl_info "$bin/crictl")" || rc=$?
	[[ "$rc" == "$expected" && "$output" == '{"status":{}}' ]] || {
		echo "Expected readiness $expected, got $rc for $conditions" >&2
		exit 1
	}
}

check_readiness 1 $'"RuntimeReady"=false\n"NetworkReady"=true\n"ContainerdHasNoDeprecationWarnings"=true'
check_readiness 0 $'"NetworkReady"=true\n"RuntimeReady"=true\n"ContainerdHasNoDeprecationWarnings"=false'
check_readiness 1 $'"NetworkReady"=false\n"RuntimeReady"=true'
check_readiness 2 '"NetworkReady"=true'
check_readiness 2 '"RuntimeReady"=true'

for scenario in failed-unit missing-artifacts network-down live-process; do
	echo "Rollback test: $scenario"
	containerd=failed kubelet=inactive pid=0
	conditions=$'"RuntimeReady"=true\n"NetworkReady"=true'
	recovery=restore
	ARTIFACT_DIR="$tmp"
	case "$scenario" in
	missing-artifacts)
		containerd=inactive
		ARTIFACT_DIR="$tmp/missing"
		;;
	network-down) conditions=$'"RuntimeReady"=true\n"NetworkReady"=false' ;;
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
