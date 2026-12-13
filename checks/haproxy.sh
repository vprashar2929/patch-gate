#!/usr/bin/env bash
# HAProxy and Keepalived on the API and MinIO load-balancer hosts.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role haproxy "$@"
fi

# systemctl mask sets LoadState=masked, so unit_loaded is false afterwards.
# prepare, resume, and post must still see that unit.
haproxy_present() {
	local load file
	load="$(haproxy_unit_state "$1" LoadState)"
	file="$(haproxy_unit_state "$1" UnitFileState)"
	[[ "$load" == "loaded" || "$load" == "masked" || "$file" == "masked" ]]
}

haproxy_matches() {
	haproxy_present haproxy.service
}

# A failed recheck must not turn a previously detected unit into an optional one.
haproxy_require_unit() {
	haproxy_present "$1" && return 0
	note_block "$1 was detected earlier but cannot be detected now"
	return 1
}

# Pre blocks on a mask. Post and repeated prepare accept an inactive masked
# service: the mask keeps the VIP away until resume.
haproxy_service_note() {
	local unit="$1"
	if [[ "$(haproxy_unit_state "$unit" UnitFileState)" == "masked" ]]; then
		if [[ "${VA_PHASE:-}" == "post" || "${VA_PHASE:-}" == "prepare" ]] &&
			[[ "$(haproxy_unit_state "$unit" ActiveState)" == "inactive" ]]; then
			note_pass "$unit is masked until resume"
		else
			note_block "$unit is masked"
		fi
		return 0
	fi
	if unit_active "$unit"; then
		note_pass "$unit is active"
	else
		note_block "$unit is not active"
	fi
}

# Only the previously observed diagnostics qualify for the deferred finding.
haproxy_known_keepalived_warning() {
	awk -v rc="$1" '
		$0 == "SECURITY VIOLATION - scripts are being executed but script_security not enabled." {
			security++; next
		}
		/^\(\/etc\/keepalived\/keepalived\.conf: Line [0-9]+\) Truncating auth_pass to 8 characters$/ {
			truncation++; next
		}
		/^[[:space:]]*$/ { next }
		{ unexpected++ }
		END {
			known = (rc == 6 && security == 1 && truncation <= 1) ||
			        (rc == 5 && security == 0 && truncation == 1)
			exit !(known && unexpected == 0)
		}
	' "$ARTIFACT_DIR/keepalived-check.txt"
}

# Record findings once per phase. Callers gate service changes on new blocks.
haproxy_config_check() {
	local blocks="$CHECK_BLOCK" rc=0
	if sudo /usr/sbin/haproxy -c -f /etc/haproxy/haproxy.cfg -f /etc/haproxy/conf.d >"$ARTIFACT_DIR/haproxy-check.txt" 2>&1; then
		note_pass "haproxy config test passed"
	else
		note_block "haproxy config test failed; see haproxy-check.txt"
	fi
	HAPROXY_HAS_KEEPALIVED=false
	if haproxy_present keepalived.service; then
		HAPROXY_HAS_KEEPALIVED=true
		sudo /usr/sbin/keepalived -t -f /etc/keepalived/keepalived.conf >"$ARTIFACT_DIR/keepalived-check.txt" 2>&1 || rc=$?
		printf '%s\n' "$rc" >"$ARTIFACT_DIR/keepalived-check.exit-code"
		if [[ "$rc" -eq 0 ]]; then
			note_pass "keepalived config test passed"
		elif [[ "$rc" -eq 5 || "$rc" -eq 6 ]] && haproxy_known_keepalived_warning "$rc"; then
			note_review "known Keepalived configuration finding is deferred (native exit $rc); see keepalived-check.txt"
		else
			note_block "keepalived config test failed (exit $rc); see keepalived-check.txt"
		fi
		if ! sudo /usr/bin/sha256sum /etc/keepalived/keepalived.conf >"$ARTIFACT_DIR/keepalived-config.sha256" 2>"$ARTIFACT_DIR/keepalived-checksum.err" ||
			[[ ! -s "$ARTIFACT_DIR/keepalived-config.sha256" ]]; then
			note_block "could not checksum Keepalived configuration; see keepalived-checksum.err"
		elif [[ "$VA_PHASE" != pre ]] && ! cmp -s "$PRE_DIR/keepalived-config.sha256" "$ARTIFACT_DIR/keepalived-config.sha256"; then
			note_block "Keepalived configuration changed or checksum missing from pre; see keepalived-config.sha256"
		fi
		if ! haproxy_vips | sort -u >"$ARTIFACT_DIR/haproxy-vips.txt" || [[ ! -s "$ARTIFACT_DIR/haproxy-vips.txt" ]]; then
			: >"$ARTIFACT_DIR/haproxy-vips.txt"
			note_block "could not read IPv4 VIPs from /etc/keepalived/keepalived.conf; expected multiline virtual_ipaddress entries"
		elif [[ "$VA_PHASE" != pre ]] && ! cmp -s "$PRE_DIR/haproxy-vips.txt" "$ARTIFACT_DIR/haproxy-vips.txt"; then
			note_block "VIP configuration changed or missing from pre; see haproxy-vips.txt"
		fi
	elif [[ "$VA_PHASE" != pre && (-f "$PRE_DIR/keepalived-config.sha256" || -f "$PRE_DIR/haproxy-vips.txt") ]]; then
		note_block "keepalived.service was present during pre but cannot be detected now"
	fi
	[[ "$CHECK_BLOCK" -eq "$blocks" ]]
}

# Only IPv4 wildcard or matching VIP bindings are expected through that VIP.
# Other HAProxy bindings are still included in the full local recovery check.
haproxy_vip_ports() {
	local vip="$1" listeners="$2"
	awk -v vip="$vip" '
		$1 == "LISTEN" {
			n = split($2, a, ":")
			port = a[n]
			address = substr($2, 1, length($2) - length(port) - 1)
			if ((address == "0.0.0.0" || address == "*" || address == vip) &&
			    port ~ /^[0-9]+$/ && port > 0 && port <= 65535) print port
		}
	' "$listeners" | sort -nu
}

# Three attempts allow a short VRRP transition without an unbounded wait.
haproxy_vip_tcp() {
	local vip="$1" port="$2" attempt
	for ((attempt = 1; attempt <= 3; attempt++)); do
		# shellcheck disable=SC2016 # positional arguments are expanded by the child
		if timeout 5 bash -c 'exec 3<>/dev/tcp/$1/$2' bash "$vip" "$port"; then
			return 0
		fi
		[[ "$attempt" -eq 3 ]] || sleep 1
	done
	return 1
}

# This client's confirmed MinIO API is HTTPS on port 9000.
haproxy_minio_health() {
	local url="https://$1:9000" path code
	for path in live cluster cluster/read; do
		printf 'Checking %s/minio/health/%s\n' "$url" "$path" >>"$ARTIFACT_DIR/haproxy-minio.txt"
		code="$(curl -q -k --noproxy '*' -sS --connect-timeout 5 --max-time 15 -o /dev/null -w '%{http_code}' \
			"$url/minio/health/$path" 2>>"$ARTIFACT_DIR/haproxy-minio.txt")" || code="request failed (${code:-000})"
		printf '%s %s %s\n' "$url" "$path" "$code" >>"$ARTIFACT_DIR/haproxy-minio.txt"
		if [[ "$code" == 200 ]]; then
			note_pass "MinIO $url $path returned 200"
		else
			note_block "MinIO $url $path returned $code; see haproxy-minio.txt"
		fi
	done
}

haproxy_health() {
	local vip port ports_file blocks listeners="$ARTIFACT_DIR/haproxy-listeners.txt"
	$HAPROXY_HAS_KEEPALIVED || return 0
	haproxy_require_unit keepalived.service || return 0
	if [[ ! -s "$ARTIFACT_DIR/haproxy-vips.txt" ]]; then
		info "VIP and MinIO probes skipped: no validated IPv4 VIPs"
		return 0
	fi
	if [[ "$VA_PHASE" != pre ]]; then listeners="$PRE_DIR/haproxy-listeners.txt"; fi
	while IFS= read -r vip; do
		ports_file="$ARTIFACT_DIR/haproxy-vip-$vip-ports.txt"
		if ! haproxy_vip_ports "$vip" "$listeners" >"$ports_file" || [[ ! -s "$ports_file" ]]; then
			note_block "no captured HAProxy IPv4 wildcard or VIP listeners for $vip"
			continue
		fi
		if haproxy_holds_ip "$vip"; then
			if [[ "$(haproxy_unit_state keepalived.service UnitFileState)" == masked ||
			"$(haproxy_unit_state haproxy.service UnitFileState)" == masked ]]; then
				note_block "VIP $vip is still local while an HA service is masked"
			else
				info "VIP $vip is local"
			fi
		elif [[ $? -eq 1 ]]; then
			info "VIP $vip is not local; its owner is not checked remotely"
		else
			note_block "could not determine whether VIP $vip is local"
		fi
		blocks="$CHECK_BLOCK"
		while IFS= read -r port; do
			printf 'Checking %s:%s\n' "$vip" "$port" >>"$ARTIFACT_DIR/haproxy-vip-tcp.txt"
			if ! haproxy_vip_tcp "$vip" "$port" >>"$ARTIFACT_DIR/haproxy-vip-tcp.txt" 2>&1; then
				note_block "VIP $vip:$port does not accept TCP connections; see haproxy-vip-tcp.txt"
				break
			fi
		done <"$ports_file"
		if [[ "$CHECK_BLOCK" -eq "$blocks" ]]; then
			note_pass "VIP $vip: all captured TCP ports are reachable from this host"
		fi
		if grep -Fxq 9000 "$ports_file"; then
			haproxy_minio_health "$vip"
		else
			info "MinIO probes skipped for $vip: no captured VIP listener on port 9000"
		fi
	done <"$ARTIFACT_DIR/haproxy-vips.txt"
}

# All maintenance phases take the original pre directory; never guess a baseline.
haproxy_baseline_check() {
	if [[ -z "$PRE_DIR" || ! -s "$PRE_DIR/haproxy-listeners.txt" ]]; then
		note_block "a pre-check directory from this host with HAProxy listeners is required; pass it to prepare, post and resume"
		return 1
	fi
	if [[ "$VA_PHASE" == prepare ]] && ! grep -Fxq haproxy "$PRE_DIR/roles.txt"; then
		note_block "haproxy is missing from the pre role list. Run a fresh pre before prepare."
		return 1
	fi
}

haproxy_collect() {
	haproxy_service_note haproxy.service
	if $HAPROXY_HAS_KEEPALIVED; then haproxy_service_note keepalived.service; fi
	if ! sudo ss -H -lntp | awk '/"haproxy"/ {print $1,$4}' | sort -u >"$ARTIFACT_DIR/haproxy-listeners.txt"; then
		note_block "could not read local HAProxy listeners"
	elif [[ "$(haproxy_unit_state haproxy.service UnitFileState)" != masked &&
	! -s "$ARTIFACT_DIR/haproxy-listeners.txt" ]]; then
		note_block "no local HAProxy listeners found"
	fi
	if [[ "$VA_PHASE" != pre ]]; then
		if [[ "$(haproxy_unit_state haproxy.service UnitFileState)" == masked ]]; then
			info "local HAProxy listener recovery is pending resume"
		else
			compare_line_sets "HAProxy listeners" "$PRE_DIR/haproxy-listeners.txt" "$ARTIFACT_DIR/haproxy-listeners.txt"
		fi
	fi
	haproxy_health
}

# host_post calls this only to exempt the exact HAProxy sockets captured in pre.
# Other missing listeners still block; resume compares the full HAProxy baseline.
haproxy_defer_masked_listeners() {
	local file
	[[ "$(haproxy_unit_state haproxy.service UnitFileState)" == masked &&
	"$(haproxy_unit_state haproxy.service ActiveState)" == inactive &&
	"$(haproxy_unit_state keepalived.service UnitFileState)" == masked &&
	"$(haproxy_unit_state keepalived.service ActiveState)" == inactive ]] || return 0
	haproxy_baseline_check || return 0
	for file in "$@"; do
		if ! comm -23 "$file" "$PRE_DIR/haproxy-listeners.txt" >"$file.filtered" || ! mv "$file.filtered" "$file"; then
			note_block "could not filter masked HAProxy listeners"
			return 1
		fi
	done
	info "HAProxy listener recovery is deferred until resume; other host listeners are still checked"
}

# Keepalived virtual addresses. A trailing prefix length is removed.
haproxy_vips() {
	sudo awk '
		$1 == "virtual_ipaddress" { grab = 1; next }
		grab && $1 == "}" { grab = 0; next }
		grab {
			if ($1 == "" || $1 ~ /^[#!]/) next
			ip = $1
			sub(/\/.*/, "", ip)
			if (split(ip, octets, /[.]/) != 4) exit 1
			for (i = 1; i <= 4; i++)
				if (octets[i] !~ /^[0-9]+$/ || octets[i] > 255) exit 1
			print ip
		}
	' /etc/keepalived/keepalived.conf
}

# 0 = local, 1 = absent, 2 = address lookup failed.
haproxy_holds_ip() {
	local addresses
	addresses="$(ip -4 -o addr show)" || return 2
	awk -v ip="$1" 'index($4, ip "/") == 1 { found = 1 } END { exit !found }' <<<"$addresses"
}

haproxy_unit_state() {
	systemctl show "$1" -p "$2" --value 2>/dev/null || true
}

# Mask keepalived first so the peer keeps the VIP, then mask haproxy.
# The mask survives reboot.
haproxy_prepare() {
	local vip ip still held=() wait_n blocks="$CHECK_BLOCK"
	haproxy_baseline_check || return 0
	haproxy_config_check || true
	haproxy_collect
	[[ "$CHECK_BLOCK" -eq "$blocks" ]] || return 0
	if ! $HAPROXY_HAS_KEEPALIVED; then
		note_pass "keepalived is not installed. No VIP was moved."
		return 0
	fi
	haproxy_require_unit keepalived.service || return 0
	while IFS= read -r vip; do
		[[ -n "$vip" ]] || continue
		if haproxy_holds_ip "$vip"; then
			held+=("$vip")
		elif [[ $? -ne 1 ]]; then
			note_block "could not determine whether VIP $vip is local. No services were masked."
			return 0
		fi
	done <"$ARTIFACT_DIR/haproxy-vips.txt"
	if [[ ${#held[@]} -eq 0 ]]; then
		note_pass "this host holds no configured VIP; HA service state was left unchanged"
		return 0
	fi
	info "this host holds ${held[*]}"
	if [[ "$(haproxy_unit_state keepalived.service UnitFileState)" != "masked" ]]; then
		if ! sudo /usr/bin/systemctl mask --now keepalived.service; then
			note_block "could not mask keepalived.service"
			return 0
		fi
	fi
	still=1
	wait_n=0
	while [[ "$wait_n" -lt 15 ]]; do
		wait_n=$((wait_n + 1))
		still=0
		for ip in "${held[@]}"; do
			if haproxy_holds_ip "$ip"; then
				still=1
			elif [[ $? -ne 1 ]]; then
				note_block "could not verify that VIP $ip left this host. Keepalived remains masked."
				return 0
			fi
		done
		[[ "$still" -eq 0 ]] && break
		sleep 2
	done
	if [[ "$still" -ne 0 ]]; then
		sudo /usr/bin/systemctl unmask keepalived.service || true
		sudo /usr/bin/systemctl start keepalived.service || true
		note_block "VIP ${held[*]} stayed on this host. keepalived was started again."
		return 0
	fi
	note_pass "VIP ${held[*]} left this host"
	if [[ "$(haproxy_unit_state haproxy.service UnitFileState)" != "masked" ]]; then
		if ! sudo /usr/bin/systemctl mask --now haproxy.service; then
			note_block "could not mask haproxy.service. keepalived stays masked."
			return 0
		fi
	fi
	if [[ "$(haproxy_unit_state keepalived.service ActiveState)" != "inactive" ||
	"$(haproxy_unit_state haproxy.service ActiveState)" != "inactive" ]]; then
		note_block "keepalived or haproxy is still active after mask"
		return 0
	fi
	note_pass "keepalived and haproxy are masked"
	haproxy_collect
}

haproxy_start_unmasked() {
	local unit="$1"
	haproxy_require_unit "$unit" || return 1
	if [[ "$(haproxy_unit_state "$unit" UnitFileState)" != "masked" ]]; then
		if systemctl is-active --quiet "$unit"; then
			note_pass "$unit is already active"
			return 0
		fi
		note_block "$unit is not masked and is not active"
		return 1
	fi
	if ! sudo /usr/bin/systemctl unmask "$unit"; then
		note_block "could not unmask $unit"
		return 1
	fi
	if ! sudo /usr/bin/systemctl start "$unit"; then
		note_block "could not start $unit"
		return 1
	fi
	if ! systemctl is-active --quiet "$unit"; then
		note_block "$unit did not become active"
		return 1
	fi
	note_pass "$unit is active"
}

# Validate before rejoining, then verify recovery even on an idempotent resume.
haproxy_resume() {
	haproxy_baseline_check || return 0
	if ! haproxy_config_check; then
		haproxy_collect
		return 0
	fi
	haproxy_start_unmasked haproxy.service || return 0
	if $HAPROXY_HAS_KEEPALIVED; then
		haproxy_start_unmasked keepalived.service || return 0
	else
		note_pass "keepalived.service is not installed"
	fi
	haproxy_collect
}

haproxy_pre() {
	haproxy_config_check || true
	haproxy_collect
}

haproxy_post() {
	haproxy_baseline_check || return 0
	haproxy_config_check || true
	haproxy_collect
}
