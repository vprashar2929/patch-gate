#!/usr/bin/env bash
# Consul server checks. Three voters in dc-1. Clients such as Vault do not match.
# Run /usr/bin/consul as the login user. sudo env_reset drops CONSUL_HTTP_ADDR,
# the CA, and the ACL token, and the API queries then fail.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role consul "$@"
fi

consul_matches() {
	unit_loaded consul.service
}

consul_collect() {
	if unit_active consul.service; then
		note_pass "consul.service is active"
	else
		note_block "consul.service is not active"
		return 0
	fi
	if consul_api members >"$ARTIFACT_DIR/consul-members.txt" 2>"$ARTIFACT_DIR/consul-members.err"; then
		note_pass "consul members succeeded"
	else
		note_block "consul members failed: $(consul_err "$ARTIFACT_DIR/consul-members.err")"
	fi
	if consul_api operator raft list-peers >"$ARTIFACT_DIR/consul-raft.txt" 2>"$ARTIFACT_DIR/consul-raft.err"; then
		awk 'NR > 1 && $5 == "true" { print $1 }' "$ARTIFACT_DIR/consul-raft.txt" | sort >"$ARTIFACT_DIR/consul-voters.txt"
		local voters
		voters="$(wc -l <"$ARTIFACT_DIR/consul-voters.txt" | tr -d ' ')"
		if [[ "$voters" -ge 3 ]]; then
			note_pass "consul raft has $voters voters"
		else
			note_block "consul raft has ${voters:-0} voters"
		fi
	else
		note_block "consul raft list-peers failed: $(consul_err "$ARTIFACT_DIR/consul-raft.err")"
	fi
	if [[ "$VA_PHASE" == pre ]]; then
		if ! declare -F check_consul_autopilot >/dev/null || ! check_consul_autopilot consul; then
			note_block "cannot run Consul Autopilot check. Copy the matching lib.sh and retry"
		fi
	fi
}

# One consul binary, no sudo, so the login shell keeps its Consul client settings.
consul_api() {
	timeout 30 /usr/bin/consul "$@"
}

consul_err() {
	local line
	line="$(head -n 1 "$1" 2>/dev/null || true)"
	printf '%s\n' "${line:-no error text}"
}

consul_pre() { consul_collect; }

consul_post() {
	consul_collect
	if [[ -f "$PRE_DIR/consul-voters.txt" && -f "$ARTIFACT_DIR/consul-voters.txt" ]]; then
		compare_line_sets "consul voters" "$PRE_DIR/consul-voters.txt" "$ARTIFACT_DIR/consul-voters.txt"
	fi
}
