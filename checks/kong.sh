#!/usr/bin/env bash
# Kong Enterprise checks. nginx -t uses /usr/local/kong.
# The status listener is taken from the live :8100 socket. It is HTTPS.
# A wildcard bind is checked on 127.0.0.1.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role kong "$@"
fi

kong_matches() {
	unit_loaded kong-enterprise-edition.service || unit_loaded kong.service
}

kong_unit() {
	if unit_loaded kong-enterprise-edition.service; then
		printf '%s\n' "kong-enterprise-edition.service"
	else
		printf '%s\n' "kong.service"
	fi
}

kong_collect() {
	local unit nginx code
	unit="$(kong_unit)"
	if unit_active "$unit"; then
		note_pass "$unit is active"
	else
		note_block "$unit is not active"
	fi
	nginx=""
	if [[ -x /usr/local/openresty/nginx/sbin/nginx ]]; then
		nginx="/usr/local/openresty/nginx/sbin/nginx"
	elif command -v nginx >/dev/null 2>&1; then
		nginx="$(command -v nginx)"
	fi
	if [[ -n "$nginx" && -f /usr/local/kong/nginx.conf ]]; then
		if sudo "$nginx" -t -p /usr/local/kong -c /usr/local/kong/nginx.conf \
			>"$ARTIFACT_DIR/kong-nginx-t.txt" 2>&1; then
			note_pass "kong nginx config test passed"
		else
			note_block "kong nginx config test failed"
		fi
	else
		note_review "kong nginx binary or /usr/local/kong/nginx.conf was not found"
	fi
	local base why
	base="$(kong_status_base)"
	if [[ -z "$base" ]]; then
		note_block "kong status port 8100 is not listening"
		return 0
	fi
	printf '%s\n' "$base" >"$ARTIFACT_DIR/kong-status-url.txt"
	code="$(curl --noproxy '*' --insecure -sS -o /dev/null -w '%{http_code}' \
		--connect-timeout 5 --max-time 10 "$base/status/ready" \
		2>"$ARTIFACT_DIR/kong-ready.err" || true)"
	if [[ "$code" == "200" ]]; then
		note_pass "kong $base/status/ready returned 200"
	else
		why="$(head -n 1 "$ARTIFACT_DIR/kong-ready.err" 2>/dev/null || true)"
		note_block "kong $base/status/ready returned ${code:-empty}${why:+: $why}"
	fi
}

# Live status listener. 0.0.0.0 and * become 127.0.0.1. The listener is TLS,
# and the check uses curl --insecure.
kong_status_base() {
	local local_addr addr port
	local_addr="$(ss -H -lnt 2>/dev/null | awk '$4 ~ /:8100$/ { print $4; exit }')"
	[[ -n "$local_addr" ]] || return 0
	port="${local_addr##*:}"
	addr="${local_addr%:*}"
	case "$addr" in
	'*' | '0.0.0.0' | '[::]' | '[::1]') addr='127.0.0.1' ;;
	esac
	printf 'https://%s:%s\n' "$addr" "$port"
}

kong_pre() { kong_collect; }
kong_post() { kong_collect; }
