#!/usr/bin/env bash
# nginx on the DMZ web servers.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role nginx "$@"
fi

nginx_matches() {
	unit_loaded nginx.service
}

nginx_collect() {
	if unit_active nginx.service; then
		note_pass "nginx.service is active"
	else
		note_block "nginx.service is not active"
	fi
	if sudo nginx -t >"$ARTIFACT_DIR/nginx-t.txt" 2>&1; then
		note_pass "nginx config test passed"
	else
		note_block "nginx config test failed"
	fi
}

nginx_pre() { nginx_collect; }
nginx_post() { nginx_collect; }
