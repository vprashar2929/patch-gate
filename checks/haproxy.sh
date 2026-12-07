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

# Pre blocks on a mask. Post accepts it: the mask is what keeps the VIP away
# until resume.
haproxy_service_note() {
	local unit="$1"
	if [[ "$(haproxy_unit_state "$unit" UnitFileState)" == "masked" ]]; then
		if [[ "${VA_PHASE:-}" == "post" ]]; then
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

haproxy_collect() {
	local cfg="/etc/haproxy/haproxy.cfg"
	haproxy_service_note haproxy.service
	if [[ -f "$cfg" ]]; then
		if sudo haproxy -c -f "$cfg" >"$ARTIFACT_DIR/haproxy-check.txt" 2>&1; then
			note_pass "haproxy config test passed"
		else
			note_block "haproxy config test failed"
		fi
	else
		note_block "haproxy config $cfg is missing"
	fi
	if haproxy_present keepalived.service; then
		haproxy_service_note keepalived.service
	fi
	ip -br -4 address >"$ARTIFACT_DIR/haproxy-addresses.txt" 2>&1 || true
}

# Keepalived virtual addresses. A trailing prefix length is removed.
haproxy_vips() {
	sudo awk '
		$1 == "virtual_ipaddress" { grab = 1; next }
		grab && $1 == "}" { grab = 0; next }
		grab {
			ip = $1
			sub(/\/.*/, "", ip)
			if (ip ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/) print ip
		}
	' /etc/keepalived/keepalived.conf
}

haproxy_holds_ip() {
	ip -4 -o addr show | awk -v ip="$1" 'index($4, ip "/") == 1 { found = 1 } END { exit !found }'
}

haproxy_unit_state() {
	systemctl show "$1" -p "$2" --value 2>/dev/null || true
}

# Mask keepalived first so the peer keeps the VIP, then mask haproxy.
# The mask survives reboot.
haproxy_prepare() {
	local conf="/etc/keepalived/keepalived.conf"
	local vip ip still held=() wait_n
	if ! haproxy_present keepalived.service; then
		note_pass "keepalived is not installed. No VIP was moved."
		return 0
	fi
	if ! sudo /usr/bin/test -r "$conf"; then
		note_block "keepalived config is missing at $conf"
		return 0
	fi
	if ! haproxy_vips >"$ARTIFACT_DIR/haproxy-vips.txt"; then
		note_block "could not read virtual addresses from $conf"
		return 0
	fi
	if [[ ! -s "$ARTIFACT_DIR/haproxy-vips.txt" ]]; then
		note_pass "keepalived has no virtual_ipaddress. No VIP was moved."
		return 0
	fi
	while IFS= read -r vip; do
		[[ -n "$vip" ]] || continue
		if haproxy_holds_ip "$vip"; then
			held+=("$vip")
		fi
	done <"$ARTIFACT_DIR/haproxy-vips.txt"
	if [[ ${#held[@]} -eq 0 ]]; then
		if [[ "$(haproxy_unit_state keepalived.service UnitFileState)" == "masked" ||
		"$(haproxy_unit_state haproxy.service UnitFileState)" == "masked" ]]; then
			note_pass "this host does not hold a keepalived VIP. Masked HA services were left masked."
		else
			note_pass "this host does not hold a keepalived VIP. HA services were left running."
		fi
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
}

haproxy_start_unmasked() {
	local unit="$1"
	if ! haproxy_present "$unit"; then
		note_pass "$unit is not installed"
		return 0
	fi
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

# Addresses from keepalived that are on an interface right now.
haproxy_owned_vips() {
	local vip owned=""
	[[ -s "$ARTIFACT_DIR/haproxy-vips.txt" ]] || return 0
	while IFS= read -r vip; do
		[[ -n "$vip" ]] || continue
		if haproxy_holds_ip "$vip"; then
			owned="${owned} ${vip}"
		fi
	done <"$ARTIFACT_DIR/haproxy-vips.txt"
	printf '%s' "${owned# }"
}

# HAProxy returns first, then keepalived. Keepalived adds the VIP after the
# process is already active, so wait before deciding. A VIP that comes back
# here is a review.
haproxy_resume() {
	local owned="" wait_n
	if [[ "$(haproxy_unit_state haproxy.service UnitFileState)" != "masked" &&
	"$(haproxy_unit_state keepalived.service UnitFileState)" != "masked" ]]; then
		note_pass "haproxy and keepalived are not masked. Nothing was resumed."
		return 0
	fi
	haproxy_start_unmasked haproxy.service || return 0
	haproxy_start_unmasked keepalived.service || return 0
	if sudo /usr/bin/test -r /etc/keepalived/keepalived.conf; then
		haproxy_vips >"$ARTIFACT_DIR/haproxy-vips.txt" || true
		if [[ -s "$ARTIFACT_DIR/haproxy-vips.txt" ]]; then
			info "waiting up to 20s for keepalived to install its virtual address"
			wait_n=0
			while [[ "$wait_n" -lt 10 ]]; do
				owned="$(haproxy_owned_vips)"
				[[ -n "$owned" ]] && break
				wait_n=$((wait_n + 1))
				[[ "$wait_n" -lt 10 ]] && sleep 2
			done
		fi
	fi
	ip -4 -o addr show >"$ARTIFACT_DIR/haproxy-addresses.txt" 2>&1 || true
	if [[ -n "$owned" ]]; then
		note_review "VIP ${owned} is on this host after keepalived started"
	else
		note_pass "no configured VIP is on this host"
	fi
}

haproxy_pre() { haproxy_collect; }

haproxy_post() {
	haproxy_collect
	if [[ -f "$PRE_DIR/haproxy-addresses.txt" ]]; then
		if cmp -s "$PRE_DIR/haproxy-addresses.txt" "$ARTIFACT_DIR/haproxy-addresses.txt"; then
			note_pass "addresses unchanged"
		else
			note_review "addresses changed. Confirm the VIP is still owned by one load balancer."
		fi
	fi
}
