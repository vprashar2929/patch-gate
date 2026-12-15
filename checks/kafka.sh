#!/usr/bin/env bash
# Kafka KRaft checks. The quorum command is MetadataQuorumCommand.
# ssl-client.properties cannot be passed through as --command-config:
# it says security.protocol=SSL and trusts /opt/kafka/ssl/kafka.p12.
# The broker certificate is /opt/kafka/ssl/kafka.keystore.p12.
# kafka_server_jaas.conf has KafkaServer and no KafkaClient section, so
# the login is copied out of that section. Java is started with sudo
# because NOEXEC cannot run kafka-metadata-quorum.sh.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role kafka "$@"
fi

kafka_matches() {
	unit_loaded kafka.service
}

kafka_broker_file() {
	sudo awk -F= '
		$0 ~ /^[[:space:]]*#/ { next }
		$1 ~ /^[[:space:]]*(node\.id|process\.roles|controller\.quorum\.voters|log\.dirs|advertised\.listeners)$/ {
			gsub(/^[[:space:]]+|[[:space:]]+$/, "", $1)
			gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
			print $1 "=" $2
		}
	' /opt/kafka/config/kraft/server.properties >"$ARTIFACT_DIR/kafka-broker.txt"
}

kafka_prop() {
	local key="$1"
	awk -F= -v k="$key" '$1 == k { print substr($0, index($0, "=") + 1); exit }' \
		"$ARTIFACT_DIR/kafka-broker.txt"
}

kafka_write_client() {
	local cfg="$1"
	sudo awk '
		function val(s) {
			x = s
			sub(/^[^=]*=/, "", x)
			gsub(/^[[:space:]]+|[[:space:]]+$/, "", x)
			gsub(/^"|"$/, "", x)
			return x
		}
		FILENAME ~ /ssl-client\.properties$/ && $0 ~ /^[[:space:]]*ssl\.keystore\.password[[:space:]]*=/ { kp = val($0) }
		FILENAME ~ /ssl-client\.properties$/ && $0 ~ /^[[:space:]]*ssl\.key\.password[[:space:]]*=/ { kkp = val($0) }
		FILENAME ~ /server\.properties$/ && $0 ~ /^[[:space:]]*ssl\.keystore\.password[[:space:]]*=/ { bp = val($0) }
		FILENAME ~ /kafka_server_jaas\.conf$/ && $0 ~ /KafkaServer/ { inks = 1 }
		inks && $0 ~ /username=/ { user = val($0) }
		inks && $0 ~ /^[[:space:]]*password=/ { pass = val($0) }
		inks && $0 ~ /};/ { inks = 0 }
		END {
			if (user == "" || pass == "" || bp == "") exit 2
			print "security.protocol=SASL_SSL"
			print "sasl.mechanism=PLAIN"
			print "sasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required username=\"" user "\" password=\"" pass "\";"
			print "ssl.keystore.type=PKCS12"
			print "ssl.keystore.location=/opt/kafka/ssl/kafka.p12"
			print "ssl.keystore.password=" kp
			if (kkp != "") print "ssl.key.password=" kkp
			print "ssl.truststore.type=PKCS12"
			print "ssl.truststore.location=/opt/kafka/ssl/kafka.keystore.p12"
			print "ssl.truststore.password=" bp
		}
	' /opt/kafka/config/ssl-client.properties \
		/opt/kafka/config/kraft/server.properties \
		/opt/kafka/config/kafka_server_jaas.conf >"$cfg"
}

kafka_java() {
	local cfg="$1" class="$2"
	shift 2
	local -a prefix
	prefix=()
	if command -v timeout >/dev/null 2>&1; then
		prefix=(timeout 90)
	fi
	"${prefix[@]}" sudo /usr/bin/java -cp '/opt/kafka/libs/*' \
		-Dlog4j.configuration=file:/opt/kafka/config/tools-log4j.properties \
		"org.apache.kafka.tools.$class" \
		--bootstrap-server "$KAFKA_BOOTSTRAP" \
		--command-config "$cfg" \
		"$@"
}

kafka_parse_quorum() {
	local src="$1"
	awk '
		function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
		/^ClusterId:/ { print "cluster_id=" trim(substr($0, index($0, ":") + 1)) }
		/^LeaderId:/ { print "leader_id=" trim(substr($0, index($0, ":") + 1)) }
		/^MaxFollowerLag:/ { print "lag=" trim(substr($0, index($0, ":") + 1)) }
		/^CurrentVoters:/ {
			line = $0
			while (match(line, /"id":[ ]*[0-9]+/)) {
				id = substr(line, RSTART, RLENGTH)
				gsub(/[^0-9]/, "", id)
				print "voter=" id
				line = substr(line, RSTART + RLENGTH)
			}
		}
	' "$src" >"$ARTIFACT_DIR/kafka-quorum-fields.txt"
}

kafka_judge_local() {
	local node voters logdir adv
	node="$(kafka_prop node.id)"
	voters="$(kafka_prop controller.quorum.voters)"
	logdir="$(kafka_prop log.dirs)"
	adv="$(kafka_prop advertised.listeners)"
	[[ -n "$node" && -n "$voters" ]] || {
		note_block "kraft/server.properties is missing node.id or controller.quorum.voters"
		return 1
	}
	note_pass "kafka node.id $node"
	printf '%s\n' "$voters" | tr ',' '\n' | sed -n 's/^\([0-9][0-9]*\)@.*/\1/p' | sort -n >"$ARTIFACT_DIR/kafka-configured-voters.txt"
	if grep -qx "$node" "$ARTIFACT_DIR/kafka-configured-voters.txt"; then
		note_pass "node.id $node is in the voter list"
	else
		note_block "node.id $node is not in controller.quorum.voters"
	fi
	KAFKA_BOOTSTRAP="${adv#SASL_SSL://}"
	if [[ -z "$KAFKA_BOOTSTRAP" || "$KAFKA_BOOTSTRAP" == "$adv" ]]; then
		note_block "advertised.listeners has no SASL_SSL address"
		return 1
	fi
	note_pass "kafka bootstrap $KAFKA_BOOTSTRAP"
	if [[ -n "$logdir" ]]; then
		df -Pk "$logdir" >"$ARTIFACT_DIR/kafka-data-df.txt" 2>&1 || note_block "cannot read disk for $logdir"
		awk 'NR > 1 && ($4 + 0) < 2097152 { exit 1 }' "$ARTIFACT_DIR/kafka-data-df.txt" ||
			note_block "kafka data directory $logdir has under 2 GiB free"
	fi
	if unit_active kafka.service; then
		note_pass "kafka.service is active"
	else
		note_block "kafka.service is not active"
	fi
	local user
	user="$(systemctl show kafka.service -p User --value 2>/dev/null || true)"
	if [[ "$user" == "kafka" ]]; then
		note_pass "kafka.service runs as kafka"
	else
		note_block "kafka.service user is ${user:-empty}"
	fi
	return 0
}

kafka_judge_status() {
	local lag count configured
	lag="$(awk -F= '$1 == "lag" { print $2; exit }' "$ARTIFACT_DIR/kafka-quorum-fields.txt")"
	awk -F= '$1 == "voter" { print $2 }' "$ARTIFACT_DIR/kafka-quorum-fields.txt" | sort -n >"$ARTIFACT_DIR/kafka-live-voters.txt"
	count="$(wc -l <"$ARTIFACT_DIR/kafka-live-voters.txt" | tr -d ' ')"
	configured="$(wc -l <"$ARTIFACT_DIR/kafka-configured-voters.txt" | tr -d ' ')"
	if [[ "$count" -eq 0 ]]; then
		note_block "quorum status did not list any voters"
		return 1
	fi
	note_pass "quorum reports $count voters"
	if [[ "$count" -ne "$configured" ]]; then
		note_block "live voters ($count) do not match configured voters ($configured)"
	else
		note_pass "live voters match the configured voter list"
	fi
	if [[ "$lag" == "0" ]]; then
		note_pass "kafka follower lag is 0"
	else
		note_block "kafka follower lag is ${lag:-unknown}"
	fi
	local majority remaining
	majority=$((configured / 2 + 1))
	remaining=$((count - 1))
	if [[ "$remaining" -ge "$majority" ]]; then
		note_pass "stopping this broker still leaves a controller majority ($remaining of $configured)"
	else
		note_block "stopping this broker would drop the controller quorum below a majority"
	fi
}

# describe --replication rows: one leader, a numeric log end offset, and lag 0.
# The screen shows each voter. The full table stays in the artifact.
kafka_judge_replication() {
	local src="$1" parsed ids leaders=0
	local node local_state="" leader=""
	parsed="$ARTIFACT_DIR/kafka-replication-offsets.txt"
	awk '
		$1 == "NodeId" {
			for (i = 1; i <= NF; i++) col[$i] = i
			next
		}
		$1 ~ /^[0-9]+$/ && col["LogEndOffset"] && col["Lag"] && col["Status"] {
			state = $(col["Status"])
			if (state != "Leader" && state != "Follower") next
			print $1 "\t" $(col["LogEndOffset"]) "\t" $(col["Lag"]) "\t" state
		}
	' "$src" | sort -n >"$parsed"
	if [[ ! -s "$parsed" ]]; then
		note_block "kafka replication did not list a voter offset"
		return 1
	fi
	node="$(kafka_prop node.id)"
	while IFS="$(printf '\t')" read -r id offset lag state; do
		[[ -n "$id" ]] || continue
		if [[ "$id" == "$node" ]]; then
			local_state="$state"
		fi
		if [[ "$state" == "Leader" ]]; then
			leader="$id"
			leaders=$((leaders + 1))
		fi
		if [[ "$offset" =~ ^[0-9]+$ && "$lag" == "0" ]]; then
			note_pass "kafka voter $id log end offset $offset lag 0 $state"
		else
			note_block "kafka voter $id log end offset ${offset:-missing} lag ${lag:-missing} $state"
		fi
	done <"$parsed"
	if [[ "$leaders" -ne 1 ]]; then
		note_block "kafka replication reports $leaders leaders"
	elif [[ "$local_state" == Leader ]]; then
		info "Kafka KRaft controller role: LEADER (local node $node)"
	elif [[ "$local_state" == Follower ]]; then
		info "Kafka KRaft controller role: FOLLOWER (local node $node, leader $leader)"
	fi
	awk -F '\t' '{ print $1 }' "$parsed" | sort -n >"$ARTIFACT_DIR/kafka-replication-voters.txt"
	if [[ -s "$ARTIFACT_DIR/kafka-configured-voters.txt" ]]; then
		if ! ids="$(comm -3 "$ARTIFACT_DIR/kafka-configured-voters.txt" "$ARTIFACT_DIR/kafka-replication-voters.txt")"; then
			note_block "could not compare kafka replication voters"
		elif [[ -n "$ids" ]]; then
			note_block "kafka replication voters do not match controller.quorum.voters"
		fi
	fi
}

# An offset may move forward during the patch. A lower offset means the
# metadata log went backwards.
kafka_compare_offsets() {
	local pre="$PRE_DIR/kafka-replication-offsets.txt"
	local post="$ARTIFACT_DIR/kafka-replication-offsets.txt"
	local moved=""
	[[ -s "$pre" && -s "$post" ]] || return 0
	moved="$(awk -F '\t' '
		NR == FNR {
			pre[$1] = $2
			next
		}
		($1 in pre) && ($2 + 0 < pre[$1] + 0) {
			print "voter " $1 " from " pre[$1] " to " $2
		}
	' "$pre" "$post")"
	if [[ -n "$moved" ]]; then
		note_block "kafka log end offset moved backwards: $(printf '%s' "$moved" | tr '\n' ' ')"
	fi
}

kafka_check_partitions() {
	local cfg="$1" node
	node="$(kafka_prop node.id)"
	# Empty filtered output is meaningful only if the client can see partitions.
	if ! kafka_java "$cfg" TopicCommand --describe >"$ARTIFACT_DIR/kafka-partitions.txt" 2>"$ARTIFACT_DIR/kafka-partitions.err"; then
		note_block "kafka topic description failed. See kafka-partitions.err"
		return 0
	fi
	if ! grep -Eq '[[:space:]]Partition:[[:space:]]+[0-9]+' "$ARTIFACT_DIR/kafka-partitions.txt"; then
		note_block "no kafka partitions visible. Check topic permissions"
		return 0
	fi

	# TopicCommand returns a partition if it matches any of these filters.
	if ! kafka_java "$cfg" TopicCommand --describe \
		--unavailable-partitions --under-replicated-partitions --under-min-isr-partitions \
		>"$ARTIFACT_DIR/kafka-unhealthy.txt" 2>"$ARTIFACT_DIR/kafka-unhealthy.err"; then
		note_block "kafka partition health query failed. See kafka-unhealthy.err"
	elif [[ -s "$ARTIFACT_DIR/kafka-unhealthy.txt" ]]; then
		note_block "kafka partitions unavailable, under-replicated or below minimum ISR. See kafka-unhealthy.txt"
	else
		note_pass "visible kafka partitions are available, fully replicated and meet minimum ISR"
	fi

	# Kafka applies the effective topic minimum. This includes a sole replica at ISR 1.
	if ! kafka_java "$cfg" TopicCommand --describe --at-min-isr-partitions \
		>"$ARTIFACT_DIR/kafka-at-min-isr.txt" 2>"$ARTIFACT_DIR/kafka-at-min-isr.err"; then
		note_block "kafka minimum ISR query failed. See kafka-at-min-isr.err"
		return 0
	fi
	if ! awk -v node="$node" '
		NF {
			isr = ""
			for (i = 1; i < NF; i++) if ($i == "Isr:") isr = $(i+1)
			if (isr !~ /^[0-9]+(,[0-9]+)*$/) exit 1
			if (index("," isr ",", "," node ",")) print
		}
	' "$ARTIFACT_DIR/kafka-at-min-isr.txt" >"$ARTIFACT_DIR/kafka-at-risk.txt"; then
		note_block "cannot read kafka in-sync replicas. See kafka-at-min-isr.txt"
	elif [[ -s "$ARTIFACT_DIR/kafka-at-risk.txt" ]]; then
		note_review "Stopping Kafka broker $node would leave partitions below minimum ISR. Review kafka-at-risk.txt and confirm downtime is approved before patching."
	else
		note_pass "no partition at minimum ISR depends on kafka broker $node"
	fi
}

kafka_collect_quorum() {
	local cfg rc
	cfg="$(mktemp "$HOME/kafka-quorum.XXXXXX")"
	KAFKA_CFG="$cfg"
	trap 'rm -f "${KAFKA_CFG:-}"' EXIT
	if ! kafka_write_client "$cfg"; then
		rm -f "$cfg"
		note_block "could not build the Kafka client settings from /opt/kafka/config"
		return 1
	fi
	info "quorum describe --status against $KAFKA_BOOTSTRAP"
	if kafka_java "$cfg" MetadataQuorumCommand describe --status >"$ARTIFACT_DIR/kafka-quorum-status.txt" 2>"$ARTIFACT_DIR/kafka-quorum-status.err"; then
		note_pass "kafka quorum status command succeeded"
	else
		rc=$?
		rm -f "$cfg"
		note_block "kafka quorum status command failed with exit $rc"
		return 1
	fi
	kafka_parse_quorum "$ARTIFACT_DIR/kafka-quorum-status.txt"
	kafka_judge_status || true
	if kafka_java "$cfg" MetadataQuorumCommand describe --replication >"$ARTIFACT_DIR/kafka-quorum-replication.txt" 2>"$ARTIFACT_DIR/kafka-quorum-replication.err"; then
		note_pass "kafka replication description succeeded"
		kafka_judge_replication "$ARTIFACT_DIR/kafka-quorum-replication.txt" || true
	else
		note_block "kafka replication description failed"
	fi
	if [[ "$VA_PHASE" == pre ]]; then
		kafka_check_partitions "$cfg"
	fi
	rm -f "$cfg"
}

kafka_pre() {
	KAFKA_BOOTSTRAP=""
	kafka_broker_file || {
		note_block "cannot read /opt/kafka/config/kraft/server.properties"
		return 0
	}
	kafka_judge_local || return 0
	kafka_collect_quorum || true
}

kafka_post() {
	KAFKA_BOOTSTRAP=""
	kafka_broker_file || {
		note_block "cannot read /opt/kafka/config/kraft/server.properties"
		return 0
	}
	kafka_judge_local || return 0
	kafka_collect_quorum || true
	if [[ -f "$PRE_DIR/kafka-quorum-fields.txt" && -f "$ARTIFACT_DIR/kafka-quorum-fields.txt" ]]; then
		local pre_id post_id
		pre_id="$(awk -F= '$1 == "cluster_id" { print $2; exit }' "$PRE_DIR/kafka-quorum-fields.txt")"
		post_id="$(awk -F= '$1 == "cluster_id" { print $2; exit }' "$ARTIFACT_DIR/kafka-quorum-fields.txt")"
		if [[ -n "$pre_id" && "$pre_id" == "$post_id" ]]; then
			note_pass "kafka cluster id unchanged"
		else
			note_block "kafka cluster id changed from ${pre_id:-missing} to ${post_id:-missing}"
		fi
		if [[ -f "$PRE_DIR/kafka-live-voters.txt" ]]; then
			compare_line_sets "kafka voters" "$PRE_DIR/kafka-live-voters.txt" "$ARTIFACT_DIR/kafka-live-voters.txt"
		fi
		kafka_compare_offsets
	fi
}
