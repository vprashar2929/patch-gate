#!/usr/bin/env bash
# MinIO data-node checks. The application binary is not part of the OS patch.
# Run the unit binary directly. sudo NOEXEC cannot start it.
# Peers come from MINIO_VOLUMES, else the unit command, else this host on port 9000.
# A MINIO_SERVER_URL outside that pool is the front door.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role minio "$@"
fi

minio_matches() {
	unit_loaded minio.service
}

minio_health() {
	local url="$1" name="$2" code why
	code="$(curl -q -k --noproxy '*' -sS -o /dev/null -w '%{http_code}' \
		--connect-timeout 5 --max-time 15 "$url" 2>"$ARTIFACT_DIR/minio-${name}.err" || true)"
	printf '%s\n' "$code" >"$ARTIFACT_DIR/minio-${name}.code"
	if [[ "$code" == "200" ]]; then
		note_pass "minio $name returned 200"
	else
		why="$(head -n 1 "$ARTIFACT_DIR/minio-${name}.err" 2>/dev/null || true)"
		note_block "minio $name returned ${code:-empty}${why:+: $why}"
	fi
}

# One KEY=value from a systemd Environment string or an EnvironmentFile.
# The raw environment can hold a root password, so callers do not save it.
minio_env_get() {
	local key="$1"
	awk -v key="$key" '
		function emit(k, v) {
			if (k == key) {
				print v
				exit
			}
		}
		{
			s = $0
			sub(/^[[:space:]]*export[[:space:]]+/, "", s)
			sub(/^[[:space:]]*#.*$/, "", s)
			while (match(s, /[A-Za-z_][A-Za-z0-9_]*=/)) {
				k = substr(s, RSTART, RLENGTH - 1)
				rest = substr(s, RSTART + RLENGTH)
				val = ""
				if (substr(rest, 1, 1) == "\"") {
					i = 2
					while (i <= length(rest)) {
						c = substr(rest, i, 1)
						if (c == "\\") {
							val = val substr(rest, i + 1, 1)
							i += 2
							continue
						}
						if (c == "\"") {
							i++
							break
						}
						val = val c
						i++
					}
					rest = substr(rest, i)
				} else {
					match(rest, /^[^[:space:]]*/)
					val = substr(rest, 1, RLENGTH)
					rest = substr(rest, RLENGTH + 1)
				}
				sub(/^[[:space:]]+/, "", rest)
				emit(k, val)
				s = rest
			}
		}
	'
}

# Expand a MinIO {1...4} range. One input line in, one or more lines out.
minio_expand_ranges() {
	local cur="$1" guard=0 grew item prefix suffix start end width i num tmp
	tmp="$(mktemp)"
	while [[ "$guard" -lt 6 ]]; do
		guard=$((guard + 1))
		grew=0
		: >"$tmp"
		while IFS= read -r item; do
			[[ -n "$item" ]] || continue
			if [[ "$item" =~ \{([0-9]+)\.\.\.([0-9]+)\} ]]; then
				grew=1
				prefix="${item%%\{"${BASH_REMATCH[1]}"..."${BASH_REMATCH[2]}"\}*}"
				suffix="${item#*\{"${BASH_REMATCH[1]}"..."${BASH_REMATCH[2]}"\}}"
				start=$((10#${BASH_REMATCH[1]}))
				end=$((10#${BASH_REMATCH[2]}))
				width=${#BASH_REMATCH[1]}
				if [[ "$start" -gt "$end" ]]; then
					i="$start"
					start="$end"
					end="$i"
				fi
				if [[ $((end - start)) -gt 32 ]]; then
					printf '%s\n' "$item" >>"$tmp"
					continue
				fi
				for ((i = start; i <= end; i++)); do
					printf -v num "%0${width}d" "$i"
					printf '%s\n' "${prefix}${num}${suffix}" >>"$tmp"
				done
			else
				printf '%s\n' "$item" >>"$tmp"
			fi
		done <<<"$cur"
		cur="$(cat "$tmp")"
		[[ "$grew" -eq 0 ]] && break
	done
	rm -f "$tmp"
	printf '%s\n' "$cur"
}

minio_read_file() {
	local file="$1"
	if [[ -r "$file" ]]; then
		cat "$file"
		return 0
	fi
	if sudo /usr/bin/test -r "$file"; then
		sudo /usr/bin/cat "$file"
		return 0
	fi
	return 1
}

# Unit environment and command line. Callers keep the root password out of the artifact.
minio_unit_text() {
	local files file pid
	systemctl show minio.service -p Environment -p ExecStart --value 2>/dev/null || true
	files="$(systemctl show minio.service -p EnvironmentFiles --value 2>/dev/null || true)"
	while IFS= read -r file; do
		file="${file%% *}"
		[[ -n "$file" && -e "$file" ]] || continue
		minio_read_file "$file" || true
	done <<<"$files"
	pid="$(systemctl show minio.service -p MainPID --value 2>/dev/null || true)"
	if [[ "$pid" =~ ^[1-9][0-9]*$ && -r "/proc/$pid/environ" ]]; then
		tr '\0' '\n' <"/proc/$pid/environ" || true
	elif [[ "$pid" =~ ^[1-9][0-9]*$ ]] && sudo /usr/bin/test -r "/proc/$pid/environ"; then
		sudo /usr/bin/cat "/proc/$pid/environ" | tr '\0' '\n' || true
	fi
}

minio_setting() {
	local key="$1"
	minio_unit_text | minio_env_get "$key"
}

# scheme://host:port with any userinfo and path removed.
minio_endpoint() {
	local url="$1" scheme rest host port
	scheme="${url%%://*}"
	[[ "$scheme" == "http" || "$scheme" == "https" ]] || return 1
	rest="${url#*://}"
	rest="${rest%%/*}"
	rest="${rest%%\?*}"
	rest="${rest#*@}"
	[[ -n "$rest" ]] || return 1
	if [[ "$rest" == *:* ]]; then
		host="${rest%%:*}"
		port="${rest##*:}"
	else
		host="$rest"
		port="9000"
	fi
	[[ -n "$host" && "$port" =~ ^[0-9]+$ ]] || return 1
	printf '%s://%s:%s\n' "$scheme" "$host" "$port"
}

minio_host() {
	local rest="${1#*://}"
	printf '%s\n' "${rest%%:*}"
}

# Server pool from MINIO_VOLUMES, otherwise from URLs on the unit command.
# One scheme://host:port per line. The public MINIO_SERVER_URL is not a pool member.
minio_pool() {
	local source url expanded
	source="$(minio_setting MINIO_VOLUMES)"
	if [[ -z "$source" ]]; then
		source="$(systemctl show minio.service -p ExecStart --value 2>/dev/null | grep -oE 'https?://[^[:space:]"<>]+' || true)"
	fi
	while IFS= read -r url; do
		[[ -n "$url" ]] || continue
		while IFS= read -r expanded; do
			[[ -n "$expanded" ]] || continue
			minio_endpoint "$expanded" 2>/dev/null || continue
		done < <(minio_expand_ranges "$url")
	done < <(printf '%s\n' "$source" | awk '{ for (i = 1; i <= NF; i++) print $i }')
}

# Only probe the scheme when discovery supplied no URL. An HTTPS error
# response still confirms TLS. Only a handshake failure (curl 35) permits HTTP.
minio_local_endpoint() {
	local addr="$1:9000" headers
	local -a probe=(-q -ksSI --noproxy '*' --connect-timeout 5 --max-time 10)
	if curl "${probe[@]}" -o /dev/null "https://$addr/minio/health/live" 2>"$ARTIFACT_DIR/minio-local-https.err"; then
		printf 'https://%s\n' "$addr"
	elif [[ $? -eq 35 ]] &&
		headers="$(curl "${probe[@]}" "http://$addr/minio/health/live" 2>"$ARTIFACT_DIR/minio-local-http.err")" &&
		grep -Eiq '^Server:[[:space:]]*MinIO[[:space:]]*$' <<<"$headers"; then
		printf 'http://%s\n' "$addr"
	else
		return 1
	fi
}

# Public API address when it is not one of the servers in the pool.
minio_front_door() {
	local pool="$1" url endpoint host
	url="$(minio_setting MINIO_SERVER_URL)"
	[[ -n "$url" ]] || return 1
	endpoint="$(minio_endpoint "$(minio_expand_ranges "$url" | head -n 1)" 2>/dev/null || true)"
	[[ -n "$endpoint" ]] || return 1
	host="$(minio_host "$endpoint")"
	if awk -v host="$host" 'index($0, "://" host ":") { found = 1 } END { exit !found }' "$pool"; then
		return 1
	fi
	printf '%s\n' "$endpoint"
}

minio_collect() {
	if unit_active minio.service; then
		note_pass "minio.service is active"
	else
		note_block "minio.service is not active"
	fi
	local bin ip base host port scheme path slug front
	local targets="$ARTIFACT_DIR/minio-pool.txt"
	bin="$(unit_exec_path minio.service)"
	bin="${bin:-/usr/local/bin/minio}"
	if "$bin" --version >"$ARTIFACT_DIR/minio-version.txt" 2>"$ARTIFACT_DIR/minio-version.err"; then
		note_pass "minio version $(head -n 1 "$ARTIFACT_DIR/minio-version.txt")"
	else
		note_block "minio version failed: $(head -n 1 "$ARTIFACT_DIR/minio-version.err" 2>/dev/null || true)"
	fi
	if ! minio_pool | sort -u >"$targets"; then
		note_block "could not save minio pool"
		return 0
	fi
	if [[ ! -s "$targets" ]]; then
		ip="$(ip -4 -o addr show scope global 2>/dev/null | awk '{ split($4, a, "/"); print a[1]; exit }')"
		if [[ -z "$ip" ]]; then
			note_block "minio has no server pool and no local address"
			return 0
		fi
		if ! base="$(minio_local_endpoint "$ip")"; then
			note_block "could not determine the local minio protocol at $ip:9000. See minio-local-*.err"
			return 0
		fi
		# A local probe is not evidence of pool membership.
		targets="$ARTIFACT_DIR/minio-local.txt"
		if ! printf '%s\n' "$base" >"$targets"; then
			note_block "could not save the local minio endpoint"
			return 0
		fi
		note_review "minio pool discovery found no endpoints. Checking only the local server at $base."
	fi
	while IFS= read -r base; do
		[[ -n "$base" ]] || continue
		scheme="${base%%://*}"
		host="$(minio_host "$base")"
		port="${base##*:}"
		for path in live cluster cluster/read 'cluster?maintenance=true'; do
			slug="${path//\//_}"
			slug="${slug//\?/_}"
			slug="${slug//=/_}"
			minio_health "${scheme}://${host}:${port}/minio/health/${path}" "${host}-${port}-${slug}"
		done
	done <"$targets"
	if front="$(minio_front_door "$targets")"; then
		host="$(minio_host "$front")"
		port="${front##*:}"
		# shellcheck disable=SC2016 # inner bash expands $1 and $2 for /dev/tcp
		if timeout 5 bash -c 'echo >/dev/tcp/$1/$2' bash "$host" "$port" 2>/dev/null; then
			note_pass "minio front door ${host}:${port} accepts TCP"
		else
			note_block "minio front door ${host}:${port} did not accept TCP"
		fi
	fi
}

minio_pre() { minio_collect; }

minio_post() {
	minio_collect
	if [[ -s "$PRE_DIR/minio-local.txt" ]]; then
		if [[ -s "$ARTIFACT_DIR/minio-pool.txt" ]]; then
			note_review "minio pre-check used only the local server. Cannot compare pool membership."
		fi
	elif [[ ! -s "$PRE_DIR/minio-pool.txt" ]] || ! sort -u "$PRE_DIR/minio-pool.txt" >"$ARTIFACT_DIR/minio-pool-pre.txt"; then
		note_block "could not read the pre-check minio pool"
	elif [[ -s "$ARTIFACT_DIR/minio-local.txt" ]]; then
		note_block "could not rediscover the minio pool recorded during pre-check"
	elif [[ -s "$ARTIFACT_DIR/minio-pool.txt" ]]; then
		compare_line_sets "minio pool" "$ARTIFACT_DIR/minio-pool-pre.txt" "$ARTIFACT_DIR/minio-pool.txt"
	fi
	if [[ -f "$PRE_DIR/minio-version.txt" && -f "$ARTIFACT_DIR/minio-version.txt" ]]; then
		local pre post
		pre="$(head -n 1 "$PRE_DIR/minio-version.txt")"
		post="$(head -n 1 "$ARTIFACT_DIR/minio-version.txt")"
		if [[ "$pre" == "$post" ]]; then
			note_pass "minio binary version unchanged"
		else
			note_block "minio binary version changed from ${pre:-empty} to ${post:-empty}"
		fi
	fi
}
