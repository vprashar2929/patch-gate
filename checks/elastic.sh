#!/usr/bin/env bash
# Elasticsearch, Graylog, and Mongo run as Docker containers on the ES host.
# Port 9200 is not published on the host. Cluster health is read from the
# container address.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role elastic "$@"
fi

elastic_matches() {
	docker_ps 2>/dev/null | grep -Eqi 'elasticsearch|graylog|mongo'
}

elastic_collect() {
	docker_ps >"$ARTIFACT_DIR/elastic-docker.txt" 2>"$ARTIFACT_DIR/elastic-docker.err" || {
		note_block "cannot list elasticsearch docker containers"
		return 0
	}
	local name
	for name in elasticsearch graylog mongo; do
		if grep -Eiq "$name" "$ARTIFACT_DIR/elastic-docker.txt" &&
			grep -Eiq "$name.*Up" "$ARTIFACT_DIR/elastic-docker.txt"; then
			note_pass "$name container is up"
		elif grep -Eiq "$name" "$ARTIFACT_DIR/elastic-docker.txt"; then
			note_block "$name container is not up"
		else
			note_block "$name container is missing"
		fi
	done
	local ip health status why
	name="$(awk 'BEGIN { IGNORECASE = 1 } $0 ~ /elasticsearch/ { print $1; exit }' "$ARTIFACT_DIR/elastic-docker.txt")"
	if [[ -z "$name" ]]; then
		note_block "elasticsearch container name is missing"
		return 0
	fi
	ip="$(elastic_container_ip "$name")"
	if [[ -z "$ip" ]]; then
		why="$(head -n 1 "$ARTIFACT_DIR/elastic-health.err" 2>/dev/null || true)"
		note_block "elasticsearch container has no address${why:+: $why}"
		return 0
	fi
	health="$(curl -sS --max-time 10 "http://${ip}:9200/_cluster/health" 2>"$ARTIFACT_DIR/elastic-health.err" || true)"
	printf '%s\n' "$health" >"$ARTIFACT_DIR/elastic-health.json"
	status="$(printf '%s' "$health" | sed -n 's/.*"status":"\([^"]*\)".*/\1/p')"
	if [[ "$status" == "green" ]]; then
		note_pass "elasticsearch cluster status is green"
	elif [[ -n "$status" ]]; then
		note_block "elasticsearch cluster status is ${status}"
	else
		why="$(head -n 1 "$ARTIFACT_DIR/elastic-health.err" 2>/dev/null || true)"
		note_block "elasticsearch health request failed${why:+: $why}"
	fi
}

# First IPv4 address of the elasticsearch container. docker is tried as the
# login user, then as one sudo binary. The address is not saved.
elastic_container_ip() {
	local name="$1" ip
	ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$name" 2>/dev/null | awk 'NF { print $1; exit }' || true)"
	if [[ -z "$ip" ]]; then
		ip="$(sudo docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$name" 2>>"$ARTIFACT_DIR/elastic-health.err" | awk 'NF { print $1; exit }' || true)"
	fi
	printf '%s\n' "$ip"
}

elastic_pre() { elastic_collect; }
elastic_post() { elastic_collect; }
