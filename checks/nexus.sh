#!/usr/bin/env bash
# Nexus Repository 3. The Test patch accepted HTTP 200 from
# /service/rest/v1/status and /service/rest/v1/status/writable.
# The default listener is HTTP on port 8081. Set NEXUS_BASE when the
# scheme, port, or context path differs, with no trailing slash.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role nexus "$@"
fi

nexus_matches() {
	systemctl list-units --type=service --all --no-legend 'nexus*' 2>/dev/null |
		grep -q . && return 0
	[[ -d /opt/sonatype/nexus || -d /opt/sonatype/nexus3 ]]
}

nexus_unit() {
	systemctl list-units --type=service --all --no-legend 'nexus*' 2>/dev/null |
		awk '{ print $1; exit }'
}

# NEXUS_BASE wins. Otherwise use the live :8081 socket over HTTP.
# A wildcard bind is checked on 127.0.0.1.
nexus_base() {
	local local_addr addr port
	if [[ -n "${NEXUS_BASE:-}" ]]; then
		printf '%s\n' "${NEXUS_BASE%/}"
		return 0
	fi
	local_addr="$(ss -H -lnt 2>/dev/null | awk '$4 ~ /:8081$/ { print $4; exit }')"
	[[ -n "$local_addr" ]] || return 0
	port="${local_addr##*:}"
	addr="${local_addr%:*}"
	case "$addr" in
	'*' | '0.0.0.0' | '[::]' | '[::1]') addr='127.0.0.1' ;;
	esac
	printf 'http://%s:%s\n' "$addr" "$port"
}

nexus_http() {
	local url="$1" name="$2" code why
	code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' \
		--connect-timeout 5 --max-time 15 "$url" \
		2>"$ARTIFACT_DIR/nexus-${name}.err" || true)"
	printf '%s\n' "$code" >"$ARTIFACT_DIR/nexus-${name}.code"
	if [[ "$code" == "200" ]]; then
		note_pass "nexus $url returned 200"
		return 0
	fi
	why="$(head -n 1 "$ARTIFACT_DIR/nexus-${name}.err" 2>/dev/null || true)"
	note_block "nexus $url returned ${code:-empty}${why:+: $why}"
}

nexus_collect() {
	local unit base
	unit="$(nexus_unit)"
	if [[ -n "$unit" ]]; then
		if unit_active "$unit"; then
			note_pass "$unit is active"
		else
			note_block "$unit is not active"
		fi
	fi
	base="$(nexus_base || true)"
	if [[ -z "$base" ]]; then
		note_block "nexus base URL is not set and nothing is listening on 8081. Set NEXUS_BASE."
		return 0
	fi
	printf '%s\n' "$base" >"$ARTIFACT_DIR/nexus-base.txt"
	nexus_http "$base/service/rest/v1/status" status
	nexus_http "$base/service/rest/v1/status/writable" writable
}

nexus_pre() { nexus_collect; }
nexus_post() { nexus_collect; }
