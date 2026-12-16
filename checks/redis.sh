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

# Return the first online replica, optionally matching a specific host:port.
redis_online_slave() {
	awk -F'[:,=]' -v expected="${2:-}" '
		$1 ~ /^slave[0-9]+$/ {
			ip = port = state = ""
			for (i = 1; i <= NF; i++) {
				if ($i == "ip") ip = $(i + 1)
				if ($i == "port") port = $(i + 1)
				if ($i == "state") state = $(i + 1)
			}
			if (expected != "" && expected != (ip ":" port)) next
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
	awk -F: -v k="$key" 'NF == 2 && $1 == k { gsub(/\r/, "", $2); print $2; exit }' "$file"
}

# Redis 6 returns a key and a value on separate lines. An empty save
# schedule is valid. An ACL error can also come back with exit status 0.
redis_config_value() {
	local key="$1" name value
	shift
	REDIS_CLI_TIMEOUT=10 redis_cli "$@" --raw CONFIG GET "$key" 2>>"$ARTIFACT_DIR/redis-cluster.err" | {
		read -r name && [[ "$name" == "$key" ]] && read -r value && printf '%s\n' "$value"
	}
}

redis_check_persistence() {
	local file="$ARTIFACT_DIR/redis-persistence.txt" label="redis" aof write rewrite save status
	if (($#)); then
		label="redis failover target $1"
		file="$ARTIFACT_DIR/redis-peer-persistence.txt"
		set -- -h "$1"
	fi
	if ! REDIS_CLI_TIMEOUT=10 redis_cli "$@" INFO persistence >"$file" 2>>"$ARTIFACT_DIR/redis-cluster.err" ||
		[[ "$(redis_field loading "$file")" != 0 ]]; then
		note_block "$label is loading or INFO persistence is unavailable. See ${file##*/}"
		return
	fi
	aof="$(redis_field aof_enabled "$file")"
	if [[ "$aof" == 1 ]]; then
		write="$(redis_field aof_last_write_status "$file")"
		rewrite="$(redis_field aof_last_bgrewrite_status "$file")"
		if [[ "$write" == ok && "$rewrite" == ok ]]; then
			note_pass "$label AOF enabled, write and rewrite status OK"
		else
			note_block "$label AOF enabled, last write=${write:-unknown}, rewrite=${rewrite:-unknown}"
		fi
	elif [[ "$aof" == 0 ]]; then
		if [[ "$VA_PHASE" == post && -r "$PRE_DIR/redis-persistence.txt" &&
			"$(redis_field aof_enabled "$PRE_DIR/redis-persistence.txt")" == 1 ]]; then
			note_review "redis AOF was enabled during pre and is now disabled"
		else
			info "$label AOF disabled"
		fi
	else
		note_review "$label AOF state unknown. See ${file##*/}"
	fi
	if ! save="$(redis_config_value save "$@")"; then
		note_review "$label cannot read CONFIG GET save. Verify the RDB schedule"
	elif [[ -n "$save" ]]; then
		status="$(redis_field rdb_last_bgsave_status "$file")"
		if [[ "$status" == ok ]]; then
			note_pass "$label automatic RDB snapshots enabled, last background save status OK"
		else
			note_block "$label automatic RDB snapshots enabled, last background save status=${status:-unknown}"
		fi
	elif [[ "$aof" == 0 ]]; then
		note_review "$label AOF and automatic RDB snapshots are disabled. Verify recovery coverage"
	else
		info "$label automatic RDB snapshots disabled"
	fi
	if grep -Eq '^(rdb_bgsave_in_progress|aof_rewrite_in_progress):1' "$file"; then
		note_review "$label background save or AOF rewrite in progress. Recheck before reboot"
	fi
}

redis_replica_ready() {
	local file="$1" label="${2:-}" role link sync
	role="$(redis_field role "$file")"
	link="$(redis_field master_link_status "$file")"
	sync="$(redis_field master_sync_in_progress "$file")"
	[[ "$role" == slave && "$link" == up && "$sync" == 0 ]] && return 0
	# Keep the failover poll quiet while the former master reconnects.
	if [[ -n "$label" ]]; then
		note_block "redis $label role=${role:-missing}, master_link_status=${link:-missing}, master_sync_in_progress=${sync:-missing}"
	fi
	return 1
}

redis_judge() {
	local info="$ARTIFACT_DIR/redis-cluster.txt" blocks="$CHECK_BLOCK"
	local state slots_ok slots_fail slots_pfail known size
	if ! redis_cli CLUSTER INFO >"$info" 2>>"$ARTIFACT_DIR/redis-cluster.err"; then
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
	local replication="$ARTIFACT_DIR/redis-replication.txt" role
	if ! redis_cli INFO replication >"$replication" 2>>"$ARTIFACT_DIR/redis-cluster.err"; then
		note_block "redis INFO replication failed. See redis-cluster.err"
		return
	fi
	role="$(redis_field role "$replication")"
	case "$role" in
	slave)
		info "redis role: REPLICA (slave)"
		if redis_replica_ready "$replication" "local replica"; then
			note_pass "redis replica link is up and initial sync is complete"
		fi
		;;
	master)
		if [[ "$VA_PHASE" == post || "$VA_PHASE" == resume ]]; then
			note_pass "redis role: MASTER"
		else
			info "redis role: MASTER"
		fi
		;;
	*) note_block "redis role is ${role:-missing}" ;;
	esac
	if [[ "$VA_PHASE" == pre || "$VA_PHASE" == prepare || "$VA_PHASE" == post ]] && ((CHECK_BLOCK == blocks)); then
		redis_check_writes "$role" "$replication"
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
	redis_check_persistence
}

redis_write_policy() {
	local minimum lag
	minimum="$(redis_config_value min-replicas-to-write "$@")" || return 1
	lag="$(redis_config_value min-replicas-max-lag "$@")" || return 1
	[[ "$minimum" =~ ^[0-9]+$ && "$lag" =~ ^[0-9]+$ ]] || return 1
	printf '%s %s\n' "$minimum" "$lag"
}

# Only pre and prepare project the loss of a replica. Post checks the live pair.
redis_check_writes() {
	local role="$1" file="$2" peer="$ARTIFACT_DIR/redis-peer-replication.txt"
	local host port minimum lag count
	local -a address
	if [[ "$role" == master ]]; then
		if [[ ! "$(redis_field connected_slaves "$file")" =~ ^[1-9][0-9]*$ ]]; then
			note_block "redis master has no connected replica"
			return
		fi
		# An online replica can already exceed the current primary's lag limit.
		if ! read -r minimum lag < <(redis_write_policy); then
			note_block "cannot verify redis write policy on local primary. Check CONFIG GET permissions"
			return
		elif ((minimum > 0 && lag > 0)); then
			count="$(redis_field min_slaves_good_slaves "$file")"
			if [[ ! "$count" =~ ^[0-9]+$ ]] || ((count < minimum)); then
				note_block "redis local primary write check failed (good replicas=${count:-unknown}, min-replicas-to-write=$minimum)"
				return
			fi
		else
			# Disabled policies can omit the good count. Estimate for the failover target.
			count="$(awk '/^slave[0-9]+:.*state=online,/ {n++} END {print n+0}' "$file")"
		fi
		host="$(redis_online_slave "$file")"
		if [[ "$VA_PHASE" == post ]]; then
			if [[ -n "$host" ]]; then
				note_pass "redis local primary has an online replica ($host) and meets its write policy"
			else
				note_block "redis local primary has no online replica"
			fi
			return
		fi
		if [[ -z "$host" ]] && redis_cli CLUSTER NODES >"$ARTIFACT_DIR/redis-nodes.txt" 2>"$ARTIFACT_DIR/redis-nodes.err"; then
			host="$(redis_my_replica "$ARTIFACT_DIR/redis-nodes.txt")"
		fi
		address=(-h "$host")
	else
		host="$(redis_field master_host "$file")"
		port="$(redis_field master_port "$file")"
		if [[ ! "$port" =~ ^[1-9][0-9]*$ ]]; then
			note_block "cannot determine redis primary port from INFO replication"
			return
		fi
		address=(-h "$host" -p "$port")
	fi
	if [[ ! "$host" =~ ^[0-9A-Za-z._-]+$ ]] ||
		! REDIS_CLI_TIMEOUT=10 redis_cli "${address[@]}" INFO replication >"$peer" 2>>"$ARTIFACT_DIR/redis-cluster.err"; then
		note_block "cannot check redis peer ${host:-unknown}. See redis-cluster.err"
		return
	fi
	if [[ "$role" == master ]]; then
		redis_replica_ready "$peer" "failover target $host" || return 0
		redis_check_persistence "$host"
		printf '%s\n' "$host" >"$ARTIFACT_DIR/redis-failover-target.txt" || {
			note_block "cannot save redis failover target"
			return
		}
	else
		if [[ "$(redis_field role "$peer")" != master ]]; then
			note_block "cannot confirm redis primary at $host. See redis-peer-replication.txt"
			return
		fi
		if [[ "$VA_PHASE" == post ]]; then
			local endpoint
			if ! endpoint="$(REDIS_CLI_TIMEOUT=10 redis_cli CLUSTER NODES 2>>"$ARTIFACT_DIR/redis-cluster.err" |
				awk '$3 ~ /(^|,)myself(,|$)/ {split($2, addr, "@"); print addr[1]}')" || [[ -z "$endpoint" ]]; then
				note_block "cannot identify this replica from CLUSTER NODES"
				return
			fi
			if [[ -z "$(redis_online_slave "$peer" "$endpoint")" ]]; then
				note_block "redis primary $host does not report replica $endpoint online"
				return
			fi
			note_pass "redis primary $host confirms replica $endpoint is online"
		fi
		count="$(redis_field min_slaves_good_slaves "$peer")"
	fi
	if ! read -r minimum lag < <(redis_write_policy "${address[@]}"); then
		note_block "cannot verify redis write policy on $host. Check CONFIG GET permissions"
	elif ((minimum == 0 || lag == 0)); then
		note_pass "redis $host has no minimum replica requirement for writes (min-replicas-to-write=$minimum, min-replicas-max-lag=$lag)"
	elif [[ ! "$count" =~ ^[0-9]+$ ]]; then
		note_block "cannot verify good replica count on redis primary $host"
	elif ((count < minimum)); then
		note_block "redis replica count $count is already below min-replicas-to-write=$minimum on $host"
	elif [[ "$VA_PHASE" == post ]]; then
		note_pass "redis primary $host meets its write policy (good replicas=$count, min-replicas-to-write=$minimum)"
	elif ((count == minimum)); then
		local risk="redis $host may reject writes for this shard during maintenance (remaining replicas=$((count - 1)), min-replicas-to-write=$minimum)"
		if [[ "$VA_PHASE" == pre ]]; then
			note_review "$risk. Confirm write downtime is approved before prepare"
		elif [[ "${ALLOW_REDIS_WRITE_DOWNTIME:-false}" == true ]]; then
			note_review "$risk. Planned write downtime acknowledged"
		else
			note_block "$risk. Use --allow-redis-write-downtime only for approved downtime"
		fi
	else
		note_pass "redis $host projected replicas after removal=$((count - 1)), min-replicas-to-write=$minimum"
	fi
}

# CLUSTER FAILOVER is sent to a replica of this master, without TAKEOVER.
# The patched node is left as a replica. resume does not promote it again.
redis_prepare() {
	redis_load_config || return 0
	if [[ "$REDIS_CLUSTER" == no ]]; then
		note_pass "redis is not clustered. No failover was run."
		return 0
	fi
	redis_ask_password || return 0
	redis_check_persistence
	redis_judge
	((CHECK_BLOCK == 0)) || return 0
	local tries why replica reply replication="$ARTIFACT_DIR/redis-replication.txt"
	if [[ "$(redis_field role "$replication")" == slave ]]; then
		note_pass "redis is already a replica. Failover was not run."
		return 0
	fi
	replica="$(cat "$ARTIFACT_DIR/redis-failover-target.txt")" || {
		note_block "cannot read redis failover target"
		return 0
	}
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
		if redis_cli INFO replication >"$replication" 2>>"$ARTIFACT_DIR/redis-cluster.err" &&
			redis_replica_ready "$replication"; then
			redis_judge
			if [[ "$(redis_field role "$replication")" != slave ]]; then
				note_block "redis did not remain a replica after CLUSTER FAILOVER"
			fi
			return 0
		fi
	done
	note_block "redis did not become a connected, synchronized replica after CLUSTER FAILOVER"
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
