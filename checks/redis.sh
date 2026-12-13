#!/usr/bin/env bash
# Redis cluster checks. A unit such as redis6379.service may use TLS.
# Port and TLS paths come from the local config.
# The password is typed at a prompt and is not saved.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role redis "$@"
fi

redis_matches() {
	systemctl list-units --type=service --all --no-legend 'redis*' 2>/dev/null | grep -q . && return 0
	[[ -f /etc/redis/redis.conf ]]
}

redis_load_config() {
	REDIS_PORT=""
	REDIS_TLS_PORT=""
	REDIS_CERT=""
	REDIS_KEY=""
	REDIS_CA=""
	REDIS_CLUSTER=""
	local settings line key val
	if ! settings="$(sudo awk '
		$1 == "port" { print "port=" $2 }
		$1 == "tls-port" { print "tls_port=" $2 }
		$1 == "tls-cert-file" { print "cert=" $2 }
		$1 == "tls-key-file" { print "key=" $2 }
		$1 == "tls-ca-cert-file" { print "ca=" $2 }
		$1 == "cluster-enabled" { print "cluster=" tolower($2) }
	' /etc/redis/redis.conf)"; then
		note_block "cannot read /etc/redis/redis.conf"
		return 1
	fi
	while IFS= read -r line; do
		key="${line%%=*}"
		val="${line#*=}"
		case "$key" in
		port) REDIS_PORT="$val" ;;
		tls_port) REDIS_TLS_PORT="$val" ;;
		cert) REDIS_CERT="$val" ;;
		key) REDIS_KEY="$val" ;;
		ca) REDIS_CA="$val" ;;
		cluster) REDIS_CLUSTER="$val" ;;
		esac
	done <<<"$settings"
	if [[ "$REDIS_CLUSTER" != yes && "$REDIS_CLUSTER" != no ]]; then
		note_block "cannot determine cluster-enabled from /etc/redis/redis.conf"
		return 1
	fi
	{
		echo "port=${REDIS_PORT}"
		echo "tls_port=${REDIS_TLS_PORT}"
		echo "cluster=${REDIS_CLUSTER}"
	} >"$ARTIFACT_DIR/redis-config.txt" || {
		note_block "cannot save redis-config.txt"
		return 1
	}
}

# Ask once per run. Enter sends no AUTH. A typed password is passed only
# through REDISCLI_AUTH for this process and is never written to an artifact.
redis_ask_password() {
	local pass
	if [[ ! -r /dev/tty ]]; then
		note_block "redis needs a terminal to ask for the password"
		return 1
	fi
	read -r -s -p "Redis password (Enter if none): " pass </dev/tty
	printf '\n' >/dev/tty
	REDIS_PASS="$pass"
	if [[ -n "$REDIS_PASS" ]]; then
		info "redis password will be used for this run and is not saved"
	else
		info "no redis password entered; AUTH will not be sent"
	fi
}

redis_cli() {
	local -a cmd
	cmd=(redis-cli --no-auth-warning)
	if [[ -n "$REDIS_TLS_PORT" && "$REDIS_TLS_PORT" != "0" ]]; then
		cmd+=(--tls -p "$REDIS_TLS_PORT" --cert "$REDIS_CERT" --key "$REDIS_KEY" --cacert "$REDIS_CA")
	else
		cmd+=(-p "${REDIS_PORT:-6379}")
	fi
	# REDIS_CLI_TIMEOUT applies only to this call. A prefix assignment sets it.
	if [[ -n "${REDIS_CLI_TIMEOUT:-}" ]]; then
		if [[ -n "${REDIS_PASS:-}" ]]; then
			REDISCLI_AUTH="$REDIS_PASS" timeout "$REDIS_CLI_TIMEOUT" "${cmd[@]}" "$@"
		else
			env -u REDISCLI_AUTH timeout "$REDIS_CLI_TIMEOUT" "${cmd[@]}" "$@"
		fi
		return
	fi
	if [[ -n "${REDIS_PASS:-}" ]]; then
		REDISCLI_AUTH="$REDIS_PASS" "${cmd[@]}" "$@"
	else
		env -u REDISCLI_AUTH "${cmd[@]}" "$@"
	fi
}

# Online replica address from INFO replication: slave0:ip=<address>,port=6379,state=online
redis_online_slave() {
	awk -F'[:,=]' '
		$1 ~ /^slave[0-9]+$/ {
			ip = ""
			state = ""
			for (i = 1; i <= NF; i++) {
				if ($i == "ip") ip = $(i + 1)
				if ($i == "state") state = $(i + 1)
			}
			if (state == "online" && ip ~ /^[0-9A-Za-z._-]+$/) {
				print ip
				exit
			}
		}
	' "$1"
}

# One connected replica of this node. CLUSTER NODES may list it before "myself".
redis_my_replica() {
	awk '
		{
			flags = $3
			split($2, addr, ":")
			ip = addr[1]
			if (flags ~ /(^|,)myself(,|$)/) self = $1
			if (flags ~ /(^|,)slave(,|$)/ && flags !~ /(^|,)fail/ && $8 == "connected" &&
				ip ~ /^[0-9A-Za-z._-]+$/ && !( $4 in slave_ip)) slave_ip[$4] = ip
		}
		END {
			if (self != "" && (self in slave_ip)) print slave_ip[self]
		}
	' "$1"
}

redis_reply_line() {
	local line
	line="$(head -n 1 "$1" 2>/dev/null || true)"
	line="${line//$'\r'/}"
	line="${line//$'\t'/ }"
	printf '%s' "${line:0:180}"
}

redis_field() {
	local key="$1" file="$2"
	awk -F: -v k="$key" '$1 == k { gsub(/\r/, "", $2); print $2; exit }' "$file"
}

redis_check_recovery() {
	local file="$1" role link sync
	role="$(redis_field role "$file")"
	case "$role" in
	slave)
		if [[ "$VA_PHASE" == post ]]; then
			info "redis role: REPLICA (slave)"
		fi
		link="$(redis_field master_link_status "$file")"
		sync="$(redis_field master_sync_in_progress "$file")"
		if [[ "$link" == up && "$sync" == 0 ]]; then
			note_pass "redis replica link is up and initial sync is complete"
		else
			note_block "redis replica master_link_status=${link:-missing}, master_sync_in_progress=${sync:-missing}"
		fi
		;;
	master)
		if [[ "$VA_PHASE" == post ]]; then
			note_pass "redis role: MASTER"
		else
			note_pass "redis is a master"
		fi
		;;
	*) note_block "redis role is ${role:-missing}" ;;
	esac
}

redis_judge() {
	local info="$ARTIFACT_DIR/redis-cluster.txt"
	local state slots_ok slots_fail slots_pfail known size
	if ! redis_cli CLUSTER INFO >"$info" 2>"$ARTIFACT_DIR/redis-cluster.err"; then
		local why
		why="$(head -n 1 "$ARTIFACT_DIR/redis-cluster.err" 2>/dev/null || true)"
		note_block "redis CLUSTER INFO failed${why:+: $why}"
		return 0
	fi
	state="$(redis_field cluster_state "$info")"
	slots_ok="$(redis_field cluster_slots_ok "$info")"
	slots_fail="$(redis_field cluster_slots_fail "$info")"
	slots_pfail="$(redis_field cluster_slots_pfail "$info")"
	known="$(redis_field cluster_known_nodes "$info")"
	size="$(redis_field cluster_size "$info")"
	if [[ "$state" == "ok" ]]; then
		note_pass "redis cluster_state is ok"
	else
		note_block "redis cluster_state is ${state:-missing}"
	fi
	if [[ "$slots_ok" == "16384" && "$slots_fail" == "0" && "${slots_pfail:-0}" == "0" ]]; then
		note_pass "redis slot map is complete"
	else
		note_block "redis slots ok=${slots_ok:-missing} fail=${slots_fail:-missing} pfail=${slots_pfail:-missing}"
	fi
	if [[ "$known" =~ ^[0-9]+$ && "$size" =~ ^[0-9]+$ ]]; then
		note_pass "redis cluster_known_nodes $known, cluster_size $size"
	else
		note_block "redis CLUSTER INFO has missing or invalid membership counts"
	fi
	local replication="$ARTIFACT_DIR/redis-replication.txt" rc=0
	redis_cli INFO replication >"$replication" 2>>"$ARTIFACT_DIR/redis-cluster.err" || rc=$?
	if [[ "$VA_PHASE" == post || "$VA_PHASE" == resume ]]; then
		if [[ "$rc" -ne 0 ]]; then
			note_block "redis INFO replication failed. See redis-cluster.err"
		else
			redis_check_recovery "$replication"
		fi
	elif [[ "$rc" -ne 0 ]]; then
		note_review "redis INFO replication failed"
	elif [[ "$VA_PHASE" == pre ]]; then
		case "$(redis_field role "$replication")" in
		master) info "redis role: MASTER" ;;
		slave) info "redis role: REPLICA (slave)" ;;
		*) info "redis role: UNKNOWN" ;;
		esac
	fi
}

redis_pre() {
	redis_load_config || return 0
	local unit
	unit="$(systemctl list-units --type=service --all --no-legend 'redis*' 2>/dev/null | awk '{ print $1; exit }')"
	if [[ -n "$unit" ]] && unit_active "$unit"; then
		note_pass "$unit is active"
	elif [[ -n "$unit" ]]; then
		note_block "$unit is not active"
	fi
	redis_ask_password || return 0
	redis_judge
}

# CLUSTER FAILOVER is sent to a replica of this master, without TAKEOVER.
# Redis rejects the command on the master. The patched node is left as a replica.
# resume does not promote it again.
redis_prepare() {
	redis_load_config || return 0
	if [[ "$REDIS_CLUSTER" == no ]]; then
		note_pass "redis is not clustered. No failover was run."
		return 0
	fi
	redis_ask_password || return 0
	local role slaves state tries why replica reply
	if ! redis_cli INFO replication >"$ARTIFACT_DIR/redis-replication.txt" 2>"$ARTIFACT_DIR/redis-cluster.err"; then
		why="$(head -n 1 "$ARTIFACT_DIR/redis-cluster.err" 2>/dev/null || true)"
		note_block "redis INFO replication failed${why:+: $why}"
		return 0
	fi
	role="$(redis_field role "$ARTIFACT_DIR/redis-replication.txt")"
	if [[ "$role" == "slave" ]]; then
		note_pass "redis is already a replica. Failover was not run."
		return 0
	fi
	if [[ "$role" != "master" ]]; then
		note_block "redis role is ${role:-missing}"
		return 0
	fi
	slaves="$(redis_field connected_slaves "$ARTIFACT_DIR/redis-replication.txt")"
	if [[ "${slaves:-0}" -lt 1 ]]; then
		note_block "redis master has no connected replica. Failover was not run."
		return 0
	fi
	if ! redis_cli CLUSTER INFO >"$ARTIFACT_DIR/redis-cluster.txt" 2>>"$ARTIFACT_DIR/redis-cluster.err"; then
		note_block "redis CLUSTER INFO failed before failover"
		return 0
	fi
	state="$(redis_field cluster_state "$ARTIFACT_DIR/redis-cluster.txt")"
	if [[ "$state" != "ok" ]]; then
		note_block "redis cluster_state is ${state:-missing}. Failover was not run."
		return 0
	fi
	replica="$(redis_online_slave "$ARTIFACT_DIR/redis-replication.txt")"
	if [[ -z "$replica" ]]; then
		if ! redis_cli CLUSTER NODES >"$ARTIFACT_DIR/redis-nodes.txt" 2>"$ARTIFACT_DIR/redis-nodes.err"; then
			why="$(redis_reply_line "$ARTIFACT_DIR/redis-nodes.err")"
			note_block "redis CLUSTER NODES failed${why:+: $why}"
			return 0
		fi
		replica="$(redis_my_replica "$ARTIFACT_DIR/redis-nodes.txt")"
	fi
	if [[ -z "$replica" ]]; then
		note_block "redis master has no connected replica address"
		return 0
	fi
	printf '%s\n' "$replica" >"$ARTIFACT_DIR/redis-failover-target.txt"
	info "redis CLUSTER FAILOVER sent to replica $replica"
	if ! REDIS_CLI_TIMEOUT=30 redis_cli -h "$replica" CLUSTER FAILOVER \
		>"$ARTIFACT_DIR/redis-failover.txt" 2>"$ARTIFACT_DIR/redis-failover.err"; then
		why="$(redis_reply_line "$ARTIFACT_DIR/redis-failover.err")"
		reply="$(redis_reply_line "$ARTIFACT_DIR/redis-failover.txt")"
		note_block "redis CLUSTER FAILOVER to $replica failed${reply:+: $reply}${why:+: $why}"
		return 0
	fi
	reply="$(redis_reply_line "$ARTIFACT_DIR/redis-failover.txt")"
	if [[ "$reply" != "OK" ]]; then
		why="$(redis_reply_line "$ARTIFACT_DIR/redis-failover.err")"
		note_block "redis CLUSTER FAILOVER to $replica did not return OK${reply:+: $reply}${why:+: $why}"
		return 0
	fi
	tries=0
	while [[ "$tries" -lt 30 ]]; do
		tries=$((tries + 1))
		sleep 2
		redis_cli INFO replication >"$ARTIFACT_DIR/redis-replication.txt" 2>>"$ARTIFACT_DIR/redis-cluster.err" || true
		role="$(redis_field role "$ARTIFACT_DIR/redis-replication.txt")"
		[[ "$role" == "slave" ]] && break
	done
	if [[ "$role" != "slave" ]]; then
		note_block "redis is still ${role:-missing} after CLUSTER FAILOVER"
		return 0
	fi
	note_pass "redis is now a replica"
	redis_judge
}

redis_resume() {
	redis_load_config || return 0
	if [[ "$REDIS_CLUSTER" == no ]]; then
		note_pass "redis is not clustered. No role was changed."
		return 0
	fi
	redis_ask_password || return 0
	redis_judge
	info "No Redis failback was run."
}

redis_post() {
	redis_pre
	if [[ ! -f "$PRE_DIR/redis-cluster.txt" || ! -f "$ARTIFACT_DIR/redis-cluster.txt" ]]; then
		return 0
	fi
	local pre_known post_known pre_size post_size
	pre_known="$(redis_field cluster_known_nodes "$PRE_DIR/redis-cluster.txt")"
	post_known="$(redis_field cluster_known_nodes "$ARTIFACT_DIR/redis-cluster.txt")"
	pre_size="$(redis_field cluster_size "$PRE_DIR/redis-cluster.txt")"
	post_size="$(redis_field cluster_size "$ARTIFACT_DIR/redis-cluster.txt")"
	if [[ ! "$pre_known" =~ ^[0-9]+$ || ! "$pre_size" =~ ^[0-9]+$ ]]; then
		note_block "redis pre-check has missing or invalid membership counts"
	elif [[ "$pre_known" == "$post_known" && "$pre_size" == "$post_size" ]]; then
		note_pass "redis cluster membership unchanged ($post_known nodes, $post_size shards)"
	else
		note_block "redis membership changed from ${pre_known}/${pre_size} to ${post_known}/${post_size}"
	fi
}
