#!/usr/bin/env bash
# Vault checks. A native unit is checked over its own API address.
# The peer comes from `vault operator members` or the local Consul catalog.
# The TLS name comes from VAULT_TLS_SERVER_NAME, the certificate that address
# presents, or the listener certificate file. An IP address is not that name.
# A Vault container can stay sealed across reboot.
# Do not sudo vault or consul: env_reset drops the TLS name and Consul settings.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role vault "$@"
fi

vault_matches() {
	unit_loaded vault.service && return 0
	docker_ps 2>/dev/null | grep -qi 'vault' && return 0
	return 1
}

# Exit 0 is unsealed. Exit 2 is sealed and still prints the status table.
# The fourth argument is a DNS name already discovered for this address.
vault_status_at() {
	local addr="$1" out="$2" err="$3" name="${4:-}" rc=0
	if [[ -z "$name" ]]; then
		name="${VAULT_TLS_SERVER_NAME:-}"
	fi
	if [[ -z "$name" ]]; then
		name="$(vault_tls_name_for "$addr" || true)"
	fi
	if [[ -n "$name" ]]; then
		printf '%s %s\n' "$addr" "$name" >>"$ARTIFACT_DIR/vault-tls-name.txt"
		VAULT_TLS_SERVER_NAME="$name" timeout 20 /usr/bin/vault status \
			-address="$addr" -tls-skip-verify=false >"$out" 2>"$err" || rc=$?
	else
		timeout 20 /usr/bin/vault status \
			-address="$addr" -tls-skip-verify=false >"$out" 2>"$err" || rc=$?
	fi
	[[ "$rc" -eq 0 || "$rc" -eq 2 ]]
}

vault_url_host() {
	local host="${1#*://}"
	host="${host%%/*}"
	host="${host%%:*}"
	host="${host#*@}"
	printf '%s\n' "$host"
}

vault_url_port() {
	local rest="${1#*://}"
	rest="${rest%%/*}"
	rest="${rest#*@}"
	if [[ "$rest" == *:* ]]; then
		printf '%s\n' "${rest##*:}"
	else
		printf '8200\n'
	fi
}

vault_is_local() {
	local host ip
	host="$(vault_url_host "$1")"
	[[ -n "$host" ]] || return 1
	[[ "$host" == "$(vault_url_host "$2")" ]] && return 0
	[[ "$host" == "$(hostname -s 2>/dev/null || true)" ]] && return 0
	[[ "$host" == "$(hostname -f 2>/dev/null || true)" ]] && return 0
	while IFS= read -r ip; do
		[[ "$host" == "$ip" ]] && return 0
	done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{ split($4, a, "/"); print a[1] }')
	return 1
}

vault_config_text() {
	local exec cfg
	exec="$(systemctl show vault.service -p ExecStart --value 2>/dev/null || true)"
	cfg="$(printf '%s\n' "$exec" | awk '
		match($0, /config=[^ ;]+/) {
			s = substr($0, RSTART + 7, RLENGTH - 7)
			gsub(/^"/, "", s)
			gsub(/"$/, "", s)
			print s
			exit
		}
	')"
	if [[ -z "$cfg" ]]; then
		cfg="/etc/vault.d/vault.hcl"
	fi
	if [[ -r "$cfg" ]]; then
		cat "$cfg"
		return 0
	fi
	if sudo /usr/bin/test -r "$cfg"; then
		sudo /usr/bin/cat "$cfg"
		return 0
	fi
	return 1
}

# First concrete DNS name. A wildcard cannot be sent as VAULT_TLS_SERVER_NAME.
vault_first_dns() {
	tr ',' '\n' | awk -F'DNS:' '
		NF > 1 {
			name = $2
			gsub(/[[:space:]]/, "", name)
			if (name != "" && name !~ /^\*/) {
				print name
				exit
			}
		}
	'
}

vault_dns_from_pem() {
	local pem name
	pem="$(cat)"
	[[ -n "$pem" ]] || return 1
	name="$(printf '%s\n' "$pem" | /usr/bin/openssl x509 -noout -ext subjectAltName 2>/dev/null | vault_first_dns || true)"
	if [[ -z "$name" ]]; then
		name="$(printf '%s\n' "$pem" | /usr/bin/openssl x509 -noout -subject 2>/dev/null |
			awk -F'CN ?= ?' 'NF > 1 { print $2; exit }' || true)"
		name="${name%%,*}"
		name="${name#"${name%%[![:space:]]*}"}"
	fi
	[[ -n "$name" ]] || return 1
	printf '%s\n' "$name"
}

# The certificate the listener sends. Verification can fail and the PEM is still here.
vault_presented_pem() {
	local host port
	host="$(vault_url_host "$1")"
	port="$(vault_url_port "$1")"
	[[ -n "$host" && "$port" =~ ^[0-9]+$ ]] || return 1
	printf '\n' | timeout 15 /usr/bin/openssl s_client -connect "${host}:${port}" -showcerts 2>/dev/null |
		awk '/-----BEGIN CERTIFICATE-----/ { show = 1 } show { print } /-----END CERTIFICATE-----/ { exit }'
}

vault_cert_path() {
	vault_config_text | awk '
		/tls_cert_file/ {
			if (match($0, /"[^"]+"/)) {
				print substr($0, RSTART + 1, RLENGTH - 2)
				exit
			}
			if (match($0, /=[[:space:]]*[^[:space:]#]+/)) {
				s = substr($0, RSTART + 1)
				gsub(/^[[:space:]]+/, "", s)
				print s
				exit
			}
		}
	'
}

vault_pem_from_file() {
	local cert="$1"
	[[ -n "$cert" ]] || return 1
	if [[ -r "$cert" ]]; then
		/usr/bin/openssl x509 -in "$cert" -outform pem 2>/dev/null
		return 0
	fi
	if sudo /usr/bin/test -r "$cert"; then
		sudo /usr/bin/cat "$cert"
		return 0
	fi
	return 1
}

# DNS name that this API address's certificate will accept.
vault_tls_name_for() {
	local addr="$1" name="" cert
	name="$(vault_presented_pem "$addr" | vault_dns_from_pem || true)"
	if [[ -z "$name" ]]; then
		cert="$(vault_cert_path 2>/dev/null || true)"
		if [[ -n "$cert" ]]; then
			name="$(vault_pem_from_file "$cert" | vault_dns_from_pem || true)"
		fi
	fi
	[[ -n "$name" ]] || return 1
	printf '%s\n' "$name"
}

# Other Vault API addresses. Empty output and status 0 means this node is alone.
# Status 1 means membership could not be read.
vault_peer_urls() {
	local self="$1" tls_name="${2:-}" url host port members_ok=0
	if [[ -n "$tls_name" ]]; then
		VAULT_TLS_SERVER_NAME="$tls_name" timeout 20 /usr/bin/vault operator members -address="$self" \
			>"$ARTIFACT_DIR/vault-members.txt" 2>"$ARTIFACT_DIR/vault-members.err" && members_ok=1
	else
		timeout 20 /usr/bin/vault operator members -address="$self" \
			>"$ARTIFACT_DIR/vault-members.txt" 2>"$ARTIFACT_DIR/vault-members.err" && members_ok=1
	fi
	if [[ "$members_ok" -eq 1 ]]; then
		if awk 'NR > 1 && $2 ~ /^https?:\/\// { found = 1 } END { exit !found }' \
			"$ARTIFACT_DIR/vault-members.txt"; then
			while IFS= read -r url; do
				[[ -n "$url" ]] || continue
				vault_is_local "$url" "$self" && continue
				printf '%s\n' "$url"
			done < <(awk 'NR > 1 && $2 ~ /^https?:\/\// { print $2 }' "$ARTIFACT_DIR/vault-members.txt")
			return 0
		fi
	fi
	if timeout 30 /usr/bin/consul catalog nodes -service=vault \
		>"$ARTIFACT_DIR/vault-catalog.txt" 2>"$ARTIFACT_DIR/vault-catalog.err"; then
		if awk 'NR > 1 && $3 ~ /^[A-Za-z0-9.:-]+$/ { found = 1 } END { exit !found }' \
			"$ARTIFACT_DIR/vault-catalog.txt"; then
			port="${self##*:}"
			[[ "$port" =~ ^[0-9]+$ ]] || port="8200"
			while IFS= read -r host; do
				[[ -n "$host" ]] || continue
				url="https://${host}:${port}"
				vault_is_local "$url" "$self" && continue
				printf '%s\n' "$url"
			done < <(awk 'NR > 1 && $3 ~ /^[A-Za-z0-9.:-]+$/ { print $3 }' "$ARTIFACT_DIR/vault-catalog.txt")
			return 0
		fi
	fi
	url="$(awk '$1 == "Active" && $2 == "Node" && $3 == "Address" { print $4; exit }' \
		"$ARTIFACT_DIR/vault-status.txt" 2>/dev/null || true)"
	if [[ "$url" == https://* || "$url" == http://* ]] && ! vault_is_local "$url" "$self"; then
		printf '%s\n' "$url"
		return 0
	fi
	return 1
}

vault_ha_mode() {
	awk '$1 == "HA" && $2 == "Mode" { print $3; exit }' "$1"
}

vault_cluster_id() {
	awk '$1 == "Cluster" && $2 == "ID" { print $3; exit }' "$1"
}

vault_first_err() {
	local line
	line="$(head -n 1 "$1" 2>/dev/null || true)"
	printf '%s\n' "${line:-no error text}"
}

vault_judge_node() {
	local label="$1" file="$2"
	if grep -q '^Sealed[[:space:]]*false' "$file"; then
		note_pass "$label is unsealed"
	elif grep -q '^Sealed[[:space:]]*true' "$file"; then
		note_block "$label is sealed"
	else
		note_block "$label did not report a seal state"
	fi
	if grep -q '^Initialized[[:space:]]*true' "$file"; then
		note_pass "$label is initialized"
	else
		note_block "$label is not initialized"
	fi
}

vault_judge_pair() {
	local local_file="$ARTIFACT_DIR/vault-status.txt"
	local peer_file="$ARTIFACT_DIR/vault-peer-status.txt"
	local local_mode peer_mode local_id peer_id
	[[ -s "$local_file" && -s "$peer_file" ]] || return 0
	local_mode="$(vault_ha_mode "$local_file")"
	peer_mode="$(vault_ha_mode "$peer_file")"
	if [[ "$local_mode" == "active" && "$peer_mode" == "standby" ]]; then
		note_pass "vault HA is active here and standby on the peer"
	elif [[ "$local_mode" == "standby" && "$peer_mode" == "active" ]]; then
		note_pass "vault HA is standby here and active on the peer"
	else
		note_block "vault HA roles are local=${local_mode:-missing} peer=${peer_mode:-missing}"
	fi
	local_id="$(vault_cluster_id "$local_file")"
	peer_id="$(vault_cluster_id "$peer_file")"
	if [[ -n "$local_id" && "$local_id" == "$peer_id" ]]; then
		printf '%s\n' "$local_id" >"$ARTIFACT_DIR/vault-cluster-id.txt"
		note_pass "vault cluster id matches the peer"
	else
		note_block "vault cluster id local=${local_id:-missing} peer=${peer_id:-missing}"
	fi
}

vault_consul() {
	if unit_active consul.service; then
		note_pass "consul.service is active"
	else
		note_block "consul.service is not active"
	fi
	if timeout 30 /usr/bin/consul members >"$ARTIFACT_DIR/vault-consul-members.txt" 2>"$ARTIFACT_DIR/vault-consul-members.err"; then
		if awk 'NR > 1 && NF { n++; if ($3 != "alive") bad++ } END { exit !(n > 0 && bad == 0) }' \
			"$ARTIFACT_DIR/vault-consul-members.txt"; then
			note_pass "consul members are alive"
		else
			note_block "consul has a member that is not alive"
		fi
	else
		note_block "consul members failed: $(vault_first_err "$ARTIFACT_DIR/vault-consul-members.err")"
	fi
	if timeout 30 /usr/bin/consul operator raft list-peers >"$ARTIFACT_DIR/vault-consul-raft.txt" 2>"$ARTIFACT_DIR/vault-consul-raft.err"; then
		if awk 'NR > 1 && NF { if ($5 == "true") v++; if ($4 == "leader") l++; if ($4 == "follower" && $8 != "0") lag++ }
			END { exit !(v >= 3 && l == 1 && lag == 0) }' "$ARTIFACT_DIR/vault-consul-raft.txt"; then
			note_pass "consul raft has three voters, one leader, and no follower lag"
		else
			note_block "consul raft quorum is short, split, or a follower is behind"
		fi
	else
		note_block "consul raft list-peers failed: $(vault_first_err "$ARTIFACT_DIR/vault-consul-raft.err")"
	fi
	if timeout 30 /usr/bin/consul operator autopilot state >"$ARTIFACT_DIR/vault-consul-autopilot.txt" 2>"$ARTIFACT_DIR/vault-consul-autopilot.err"; then
		local healthy tolerance
		healthy="$(awk '/^Healthy:/ { print $2; exit }' "$ARTIFACT_DIR/vault-consul-autopilot.txt")"
		tolerance="$(awk '/^Failure Tolerance:/ { print $3; exit }' "$ARTIFACT_DIR/vault-consul-autopilot.txt")"
		if [[ "$healthy" == "true" && "$tolerance" =~ ^[0-9]+$ && "$tolerance" -ge 1 ]]; then
			note_pass "consul autopilot is healthy with failure tolerance $tolerance"
		else
			note_block "consul autopilot healthy=${healthy:-missing} failure tolerance=${tolerance:-missing}"
		fi
	else
		note_block "consul autopilot failed: $(vault_first_err "$ARTIFACT_DIR/vault-consul-autopilot.err")"
	fi
}

vault_judge_group() {
	local file mode cid first="" active=0 standby=0
	for file in "$ARTIFACT_DIR"/vault-status.txt "$ARTIFACT_DIR"/vault-peer-status.txt "$ARTIFACT_DIR"/vault-peer-status-*.txt; do
		[[ -f "$file" ]] || continue
		mode="$(vault_ha_mode "$file")"
		case "$mode" in
		active) active=$((active + 1)) ;;
		standby) standby=$((standby + 1)) ;;
		*)
			note_block "vault HA mode is ${mode:-missing}"
			return 0
			;;
		esac
		cid="$(vault_cluster_id "$file")"
		if [[ -z "$first" ]]; then
			first="$cid"
		elif [[ -z "$cid" || "$cid" != "$first" ]]; then
			note_block "vault cluster id differs across nodes"
			return 0
		fi
	done
	if [[ "$active" -eq 1 && "$standby" -ge 1 && -n "$first" ]]; then
		printf '%s\n' "$first" >"$ARTIFACT_DIR/vault-cluster-id.txt"
		note_pass "vault HA has one active node and a shared cluster id"
	else
		note_block "vault HA has ${active} active and ${standby} standby nodes"
	fi
}

vault_native() {
	local ip addr peer n=0 out err label tls_name=""
	if unit_active vault.service; then
		note_pass "vault.service is active"
	else
		note_block "vault.service is not active"
		return 0
	fi
	if [[ -n "${VAULT_ADDR:-}" ]]; then
		addr="$VAULT_ADDR"
	else
		ip="$(ip -4 -o addr show scope global 2>/dev/null | awk '{ split($4, a, "/"); print a[1]; exit }')"
		if [[ -z "$ip" ]]; then
			note_block "vault status has no local address"
			vault_consul
			return 0
		fi
		addr="https://${ip}:8200"
	fi
	printf '%s\n' "$addr" >"$ARTIFACT_DIR/vault-address.txt"
	tls_name="${VAULT_TLS_SERVER_NAME:-}"
	if [[ -z "$tls_name" ]]; then
		tls_name="$(vault_tls_name_for "$addr" || true)"
	fi
	if [[ -z "$tls_name" ]]; then
		info "vault TLS server name was not found. Export VAULT_TLS_SERVER_NAME when the certificate name differs from the address."
	fi
	if vault_status_at "$addr" "$ARTIFACT_DIR/vault-status.txt" "$ARTIFACT_DIR/vault-status.err" "$tls_name"; then
		vault_judge_node "vault" "$ARTIFACT_DIR/vault-status.txt"
	else
		note_block "vault status failed: $(vault_first_err "$ARTIFACT_DIR/vault-status.err")"
	fi
	if vault_peer_urls "$addr" "$tls_name" >"$ARTIFACT_DIR/vault-peer-address.txt"; then
		if [[ ! -s "$ARTIFACT_DIR/vault-peer-address.txt" ]]; then
			note_pass "vault has no other node in this cluster"
		else
			while IFS= read -r peer; do
				[[ -n "$peer" ]] || continue
				n=$((n + 1))
				if [[ "$n" -eq 1 ]]; then
					out="$ARTIFACT_DIR/vault-peer-status.txt"
					err="$ARTIFACT_DIR/vault-peer-status.err"
					label="vault peer"
				else
					out="$ARTIFACT_DIR/vault-peer-status-${n}.txt"
					err="$ARTIFACT_DIR/vault-peer-status-${n}.err"
					label="vault peer $peer"
				fi
				if vault_status_at "$peer" "$out" "$err"; then
					vault_judge_node "$label" "$out"
				else
					note_block "vault peer status failed: $(vault_first_err "$err")"
				fi
			done <"$ARTIFACT_DIR/vault-peer-address.txt"
			if [[ "$n" -eq 1 ]]; then
				vault_judge_pair
			elif [[ "$n" -gt 1 ]]; then
				vault_judge_group
			fi
		fi
	else
		note_block "vault peer is not known for $addr"
	fi
	vault_consul
}

vault_docker() {
	docker_ps >"$ARTIFACT_DIR/vault-docker.txt" 2>"$ARTIFACT_DIR/vault-docker.err" || {
		note_block "cannot list docker containers for vault"
		return 0
	}
	if grep -qi 'vault' "$ARTIFACT_DIR/vault-docker.txt"; then
		note_pass "vault container is listed"
	else
		note_block "vault container is not listed"
	fi
	note_review "this host runs Vault in Docker. A sealed container after reboot needs a manual unseal."
}

vault_pre() {
	if unit_loaded vault.service; then
		vault_native
	else
		vault_docker
	fi
}

vault_post() {
	vault_pre
	if [[ ! -f "$PRE_DIR/vault-cluster-id.txt" || ! -f "$ARTIFACT_DIR/vault-cluster-id.txt" ]]; then
		return 0
	fi
	local pre_id post_id
	pre_id="$(head -n 1 "$PRE_DIR/vault-cluster-id.txt")"
	post_id="$(head -n 1 "$ARTIFACT_DIR/vault-cluster-id.txt")"
	if [[ -n "$post_id" && "$pre_id" == "$post_id" ]]; then
		note_pass "vault cluster id is unchanged"
	else
		note_block "vault cluster id changed from ${pre_id:-missing} to ${post_id:-missing}"
	fi
}
