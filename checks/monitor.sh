#!/usr/bin/env bash
# Prometheus and Grafana containers. gitrun2 publishes Grafana on 3000 and
# Prometheus on 9090. mon1 publishes 9090 and 9100.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role monitor "$@"
fi

monitor_matches() {
	docker_ps 2>/dev/null | grep -Eqi 'prometheus|grafana'
}

monitor_http() {
	local url="$1" expect="$2" name="$3" code
	local body="$ARTIFACT_DIR/monitor-${name}.txt"
	if ! code="$(curl -sS --max-time 10 -o "$body" -w '%{http_code}' "$url" 2>"$ARTIFACT_DIR/monitor-${name}.err")"; then
		note_block "$name health request failed. See monitor-${name}.err"
	elif [[ "$code" != 200 ]]; then
		note_block "$name health returned HTTP ${code:-unknown}"
	elif grep -Eq "$expect" "$body"; then
		note_pass "$name health matched"
	else
		note_block "$name health did not match"
	fi
}

monitor_collect() {
	docker_ps >"$ARTIFACT_DIR/monitor-docker.txt" 2>"$ARTIFACT_DIR/monitor-docker.err" || {
		note_block "cannot list monitoring containers"
		return 0
	}
	if grep -Eiq 'prometheus' "$ARTIFACT_DIR/monitor-docker.txt"; then
		if grep -Eiq 'prometheus.*Up' "$ARTIFACT_DIR/monitor-docker.txt"; then
			note_pass "prometheus container is up"
		else
			note_block "prometheus container is not up"
		fi
		monitor_http "http://127.0.0.1:9090/-/healthy" "Healthy" prometheus
	fi
	if grep -Eiq 'grafana' "$ARTIFACT_DIR/monitor-docker.txt"; then
		if grep -Eiq 'grafana.*Up' "$ARTIFACT_DIR/monitor-docker.txt"; then
			note_pass "grafana container is up"
		else
			note_block "grafana container is not up"
		fi
		monitor_http "http://127.0.0.1:3000/api/health" '"database"[[:space:]]*:[[:space:]]*"ok"' grafana
	fi
}

monitor_pre() { monitor_collect; }
monitor_post() { monitor_collect; }
