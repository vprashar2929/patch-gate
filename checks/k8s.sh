#!/usr/bin/env bash
# Kubernetes node checks. Masters also have etcd. Workers do not.
# Binaries are under /usr/local/bin. Readiness from this host is local:
# kubelet, containerd, and crictl. API /readyz runs when admin.conf is present.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role k8s "$@"
fi

k8s_matches() {
	unit_loaded kubelet.service
}

k8s_version() {
	local bin="$1" out="$2"
	if [[ -x "$bin" ]]; then
		"$bin" --version >"$out" 2>"$out.err"
	else
		sudo "$bin" --version >"$out" 2>"$out.err"
	fi
}

k8s_unit() {
	local unit="$1"
	if unit_active "$unit"; then
		note_pass "$unit is active"
	else
		note_block "$unit is not active"
	fi
}

# Ask crictl to pair each condition with its own boolean, regardless of JSON
# field order. Keep the full JSON from the same response as the only stdout.
# Return 0 for ready, 1 for explicitly false and 2 for unknown.
k8s_crictl_info() {
	local crictl="$1" reply
	shift
	local format='{{with index . "status"}}
{{range .conditions}}{{printf "%q=%t\n" .type .status}}{{end}}
{{else}}
"RuntimeReady"={{printf "%t" (index . "runtimeReady")}}
"NetworkReady"={{printf "%t" (index . "networkReady")}}
{{end}}
{{json .}}'
	reply="$(sudo "$crictl" "$@" info -o go-template --template "$format")" || return 2
	awk '
		/^"RuntimeReady"=true$/ { runtime=1 }
		/^"NetworkReady"=true$/ { network=1 }
		/^"(RuntimeReady|NetworkReady)"=false$/ { bad=1 }
		/^[{].*[}]$/ { print; info=1 }
		END {
			if (bad) exit 1
			if (!(runtime && network && info)) exit 2
		}
	' <<<"$reply"
}

k8s_crictl() {
	local state=0
	if [[ ! -x /usr/local/bin/crictl ]]; then
		note_review "crictl is not installed at /usr/local/bin/crictl"
		return 0
	fi
	k8s_crictl_info /usr/local/bin/crictl >"$ARTIFACT_DIR/crictl-info.txt" 2>"$ARTIFACT_DIR/crictl-info.err" || state=$?
	if [[ ! -s "$ARTIFACT_DIR/crictl-info.txt" ]]; then
		note_review "crictl info failed"
	elif [[ "$state" -eq 0 ]]; then
		note_pass "containerd runtime and network are ready"
	elif [[ "$state" -eq 1 ]]; then
		note_block "containerd RuntimeReady or NetworkReady is false"
	else
		note_review "crictl info is missing RuntimeReady or NetworkReady"
	fi
}

k8s_readyz() {
	local code why rc
	code="$(k8s_kubectl get --raw='/readyz' 2>"$ARTIFACT_DIR/readyz.err")"
	rc=$?
	if [[ "$rc" -eq 127 ]]; then
		info "no admin.conf on this host; node Ready is checked from a master"
		return 0
	fi
	code="${code//[[:space:]]/}"
	printf '%s\n' "$code" >"$ARTIFACT_DIR/readyz.txt"
	if [[ "$rc" -eq 0 && "$code" == "ok" ]]; then
		note_pass "API /readyz is ok"
	else
		why="$(k8s_log_line "$ARTIFACT_DIR/readyz.err")"
		note_block "API /readyz returned ${code:-empty}${why:+: $why}"
	fi
}

# One flag from an etcd argv file. Flags are --name=value or --name<newline>value.
k8s_etcd_opt() {
	awk -v name="$2" '
		$0 == "--" name { if (getline v) print v; exit }
		index($0, "--" name "=") == 1 { print substr($0, length(name) + 4); exit }
	' "$1"
}

k8s_unquote() {
	local v="$1"
	v="${v#\"}"
	v="${v%\"}"
	v="${v#\'}"
	v="${v%\'}"
	printf '%s' "$v"
}

# Value of one KEY=VALUE entry. A surrounding pair of quotes is removed.
k8s_etcd_env_get() {
	awk -F= -v key="$2" '
		$1 == key {
			print substr($0, length(key) + 2)
			exit
		}
	' "$1"
}

# Keep the first value already recorded for a key.
k8s_etcd_env_add() {
	local line key
	while IFS= read -r line; do
		line="${line#export }"
		[[ "$line" == ETCD_* ]] || continue
		key="${line%%=*}"
		if ! grep -q "^${key}=" "$ARTIFACT_DIR/etcd-env.txt" 2>/dev/null; then
			printf '%s\n' "$line" >>"$ARTIFACT_DIR/etcd-env.txt"
		fi
	done
}

# This etcd is often started as a bare /usr/local/bin/etcd. The listen URL
# and certificates then live in the process environment or a config file,
# not in argv. ExecStart is also read because a /proc cmdline read can stop
# at the first NUL.
k8s_etcd_collect() {
	local pid raw envfile
	: >"$ARTIFACT_DIR/etcd-argv.txt"
	: >"$ARTIFACT_DIR/etcd-env.txt"
	systemctl show etcd.service -p ExecStart --value >"$ARTIFACT_DIR/etcd-execstart.txt" 2>/dev/null || true
	awk '
		{
			start = index($0, "argv[]=")
			if (start == 0) next
			rest = substr($0, start + 7)
			stop = index(rest, " ; ")
			if (stop > 0) rest = substr(rest, 1, stop - 1)
			n = split(rest, a, " ")
			for (i = 1; i <= n; i++) if (a[i] != "") print a[i]
		}
	' "$ARTIFACT_DIR/etcd-execstart.txt" >"$ARTIFACT_DIR/etcd-argv.txt"
	pid="$(systemctl show etcd.service -p MainPID --value 2>/dev/null || true)"
	if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
		raw="$(mktemp)"
		if [[ -r "/proc/$pid/cmdline" ]]; then
			tr '\0' '\n' <"/proc/$pid/cmdline" >"$raw" || true
		else
			sudo /usr/bin/cat "/proc/$pid/cmdline" | tr '\0' '\n' >"$raw" || true
		fi
		if grep -q '^--' "$raw"; then
			cp "$raw" "$ARTIFACT_DIR/etcd-argv.txt"
		fi
		rm -f "$raw"
		raw="$(mktemp)"
		if [[ -r "/proc/$pid/environ" ]]; then
			tr '\0' '\n' <"/proc/$pid/environ" >"$raw" || true
		else
			sudo /usr/bin/cat "/proc/$pid/environ" | tr '\0' '\n' >"$raw" || true
		fi
		k8s_etcd_env_add <"$raw"
		rm -f "$raw"
	fi
	systemctl show etcd.service -p Environment --value 2>/dev/null | tr ' ' '\n' | k8s_etcd_env_add || true
	while IFS= read -r envfile; do
		[[ -n "$envfile" ]] || continue
		raw="$(mktemp)"
		if [[ -r "$envfile" ]]; then
			cat "$envfile" >"$raw" || true
		else
			sudo /usr/bin/cat "$envfile" >"$raw" || true
		fi
		k8s_etcd_env_add <"$raw"
		rm -f "$raw"
	done < <(systemctl show etcd.service -p EnvironmentFiles --value 2>/dev/null | awk '{
		for (i = 1; i <= NF; i++) if ($i ~ /^\//) print $i
	}')
}

k8s_etcd_field() {
	local flag="$1" envkey="$2" cfgkey="$3" v
	v="$(k8s_etcd_opt "$ARTIFACT_DIR/etcd-argv.txt" "$flag")"
	if [[ -z "$v" && -s "$ARTIFACT_DIR/etcd-env.txt" ]]; then
		v="$(k8s_etcd_env_get "$ARTIFACT_DIR/etcd-env.txt" "$envkey")"
	fi
	if [[ -z "$v" && -f "$ARTIFACT_DIR/etcd-config-keys.txt" ]]; then
		v="$(k8s_etcd_env_get "$ARTIFACT_DIR/etcd-config-keys.txt" "$cfgkey")"
	fi
	k8s_unquote "$v"
}

k8s_etcd() {
	unit_loaded etcd.service || return 0
	k8s_unit etcd.service
	if [[ ! -x /usr/local/bin/etcdctl ]]; then
		note_review "etcd.service is installed and etcdctl is not at /usr/local/bin/etcdctl"
		return 0
	fi
	local ca cert key urls url client_cert client_key why dir cfg
	local -a K8S_ETCD_ARGS
	k8s_etcd_collect
	ca="$(k8s_etcd_field trusted-ca-file ETCD_TRUSTED_CA_FILE ca)"
	cert="$(k8s_etcd_field cert-file ETCD_CERT_FILE cert)"
	key="$(k8s_etcd_field key-file ETCD_KEY_FILE key)"
	urls="$(k8s_etcd_field listen-client-urls ETCD_LISTEN_CLIENT_URLS urls)"
	if [[ -z "$ca" || -z "$cert" || -z "$key" || -z "$urls" ]]; then
		cfg="$(k8s_etcd_field config-file ETCD_CONFIG_FILE "")"
		if [[ -n "$cfg" ]] && sudo /usr/bin/test -r "$cfg"; then
			sudo awk '
				function unquote(v) {
					gsub(/^["'\'']|["'\'']$/, "", v)
					return v
				}
				$1 == "listen-client-urls:" { print "urls=" unquote($2) }
				$1 == "cert-file:" { print "cert=" unquote($2) }
				$1 == "key-file:" { print "key=" unquote($2) }
				$1 == "trusted-ca-file:" { print "ca=" unquote($2) }
			' "$cfg" >"$ARTIFACT_DIR/etcd-config-keys.txt" || true
			[[ -n "$ca" ]] || ca="$(k8s_etcd_field trusted-ca-file ETCD_TRUSTED_CA_FILE ca)"
			[[ -n "$cert" ]] || cert="$(k8s_etcd_field cert-file ETCD_CERT_FILE cert)"
			[[ -n "$key" ]] || key="$(k8s_etcd_field key-file ETCD_KEY_FILE key)"
			[[ -n "$urls" ]] || urls="$(k8s_etcd_field listen-client-urls ETCD_LISTEN_CLIENT_URLS urls)"
		fi
	fi
	if [[ -z "$ca" || -z "$cert" || -z "$key" || -z "$urls" ]]; then
		note_review "etcd has no listen-client-urls or certificate in its command line, environment, or config file"
		return 0
	fi
	client_cert="$cert"
	client_key="$key"
	dir="$(dirname "$cert")"
	if sudo /usr/bin/test -r "$dir/healthcheck-client.crt" &&
		sudo /usr/bin/test -r "$dir/healthcheck-client.key"; then
		client_cert="$dir/healthcheck-client.crt"
		client_key="$dir/healthcheck-client.key"
	fi
	while IFS= read -r url; do
		url="${url//[[:space:]]/}"
		[[ "$url" == http://* || "$url" == https://* ]] || continue
		K8S_ETCD_ARGS=(--endpoints="$url" --cacert="$ca" --cert="$client_cert" --key="$client_key")
		if k8s_etcd_cmd endpoint health >"$ARTIFACT_DIR/etcd-health.txt" 2>"$ARTIFACT_DIR/etcd-health.err" &&
			grep -q 'is healthy' "$ARTIFACT_DIR/etcd-health.txt"; then
			note_pass "etcd endpoint $url is healthy"
			k8s_etcd_cluster_health && k8s_etcd_leader_info "${urls//[[:space:]]/}"
			return 0
		fi
	done < <(printf '%s\n' "$urls" | tr ',' '\n')
	why="$(k8s_log_line "$ARTIFACT_DIR/etcd-health.err")"
	[[ -n "$why" ]] || why="$(k8s_log_line "$ARTIFACT_DIR/etcd-health.txt")"
	note_review "etcd is active; endpoint health failed${why:+: $why}"
}

k8s_collect() {
	k8s_unit kubelet.service
	k8s_unit containerd.service
	local version="$ARTIFACT_DIR/containerd-version.txt"
	if k8s_version /usr/local/bin/containerd "$version" && [[ -s "$version" ]]; then
		note_pass "containerd $(head -n 1 "$version")"
	else
		note_block "could not read containerd version. See containerd-version.txt.err"
	fi
	k8s_version /usr/local/bin/kubelet "$ARTIFACT_DIR/kubelet-version.txt" ||
		note_review "could not read kubelet version"
	k8s_crictl
	k8s_etcd
	k8s_readyz
}

k8s_pre() {
	k8s_collect
}

k8s_post() {
	k8s_collect
	if [[ -s "$PRE_DIR/containerd-version.txt" && -s "$ARTIFACT_DIR/containerd-version.txt" ]]; then
		local pre post
		pre="$(head -n 1 "$PRE_DIR/containerd-version.txt")"
		post="$(head -n 1 "$ARTIFACT_DIR/containerd-version.txt")"
		if [[ "$pre" == "$post" ]]; then
			note_pass "containerd version unchanged"
		else
			note_review "containerd version changed from ${pre:-empty} to ${post:-empty}"
		fi
	fi
}

# kubectl with the local admin.conf. Empty output and status 127 means this
# host cannot talk to the API. Workers do not have admin.conf.
k8s_kubectl() {
	local bin
	bin="$(command -v kubectl 2>/dev/null || true)"
	[[ -n "$bin" ]] || bin="/usr/local/bin/kubectl"
	if [[ -r /etc/kubernetes/admin.conf ]]; then
		"$bin" --kubeconfig /etc/kubernetes/admin.conf "$@"
		return $?
	fi
	if sudo /usr/bin/test -r /etc/kubernetes/admin.conf; then
		sudo "$bin" --kubeconfig /etc/kubernetes/admin.conf "$@"
		return $?
	fi
	return 127
}

k8s_log_line() {
	local line
	line="$(tail -n 1 "$1" 2>/dev/null || true)"
	line="${line//$'\r'/}"
	line="${line//$'\t'/ }"
	printf '%s' "${line:0:180}"
}

# One API node name. A short name matches that name or that name plus a domain.
k8s_resolve_node() {
	local want="$1" line names why count=0 found=""
	if ! names="$(k8s_kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>"$ARTIFACT_DIR/k8s-nodes.err")"; then
		why="$(k8s_log_line "$ARTIFACT_DIR/k8s-nodes.err")"
		note_block "could not resolve node $want${why:+: $why}"
		return 1
	fi
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		if [[ "$line" == "$want" || "$line" == "$want".* ]]; then
			count=$((count + 1))
			found="$line"
		fi
	done <<<"$names"
	if [[ "$count" -ne 1 ]]; then
		why="$(k8s_log_line "$ARTIFACT_DIR/k8s-nodes.err")"
		note_block "node $want matched $count API names${why:+: $why}"
		return 1
	fi
	K8S_NODE="$found"
	printf '%s\n' "$K8S_NODE" >"$ARTIFACT_DIR/k8s-node.txt"
	info "API node $K8S_NODE"
}

# 0: control plane, 1: worker, 2: lookup failed.
k8s_control_plane() {
	local labels
	# shellcheck disable=SC2016 # go-template keeps its own $k and $v
	if ! labels="$(k8s_kubectl get node "$1" -o go-template='{{range $k, $v := .metadata.labels}}{{$k}}{{"\n"}}{{end}}' 2>>"$ARTIFACT_DIR/k8s-nodes.err")"; then
		return 2
	fi
	printf '%s\n' "$labels" | grep -Fxq 'node-role.kubernetes.io/control-plane' && return 0
	printf '%s\n' "$labels" | grep -Fxq 'node-role.kubernetes.io/master' && return 0
	return 1
}

k8s_unschedulable() {
	local value
	value="$(k8s_kubectl get node "$1" -o jsonpath='{.spec.unschedulable}' 2>>"$ARTIFACT_DIR/k8s-nodes.err")" || return 1
	# An unset field means schedulable only after a successful lookup.
	case "$value" in
	true | false | "") printf '%s\n' "${value:-false}" ;;
	*) return 1 ;;
	esac
}

k8s_resume_conditions() {
	local node="$1" type status ready=Unknown memory=Unknown disk=Unknown pid=Unknown
	local conditions="$ARTIFACT_DIR/k8s-node-conditions.txt"
	# Some network plugins omit NetworkUnavailable.
	local network=unreported
	if ! k8s_kubectl get node "$node" --request-timeout=10s \
		-o jsonpath='{range .status.conditions[*]}{.type}{" "}{.status}{"\n"}{end}' \
		>"$conditions" 2>>"$ARTIFACT_DIR/k8s-nodes.err"; then
		note_block "could not read conditions for $node. Uncordon was not run."
		return 1
	fi
	while read -r type status; do
		case "$type" in
		Ready) ready="$status" ;;
		MemoryPressure) memory="$status" ;;
		DiskPressure) disk="$status" ;;
		PIDPressure) pid="$status" ;;
		NetworkUnavailable) network="$status" ;;
		esac
	done <"$conditions"
	if [[ "$ready" != True || "$memory" != False || "$disk" != False || "$pid" != False ||
		("$network" != unreported && "$network" != False) ]]; then
		note_block "$node Ready=$ready MemoryPressure=$memory DiskPressure=$disk PIDPressure=$pid NetworkUnavailable=$network. Uncordon was not run."
		return 1
	fi
	note_pass "$node is Ready with no pressure or reported network outage"
}

# etcdctl table rows. endpoint, id, is-leader, is-learner, errors.
k8s_etcd_status_fields() {
	awk -F'|' '
		function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
		$0 ~ /https?:\/\// {
			ep = trim($2); id = trim($3); leader = trim($6); learner = trim($7); err = trim($11)
			if (ep ~ /^https?:\/\// && id ~ /^[0-9a-fA-F]+$/)
				print ep "\t" id "\t" leader "\t" learner "\t" err
		}
	' "$1"
}

# etcdctl member list rows. id, status, name, client URLs, is-learner.
k8s_etcd_member_fields() {
	awk -F'|' '
		function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
		$0 ~ /https?:\/\// {
			id = trim($2); status = trim($3); name = trim($4); clients = trim($6); learner = trim($7)
			if (id ~ /^[0-9a-fA-F]+$/)
				print id "\t" status "\t" name "\t" clients "\t" learner
		}
	' "$1"
}

k8s_etcd_leader_id() {
	local ep id leader learner err
	while IFS=$'\t' read -r ep id leader learner err; do
		if [[ "$leader" == "true" ]]; then
			printf '%s' "$id"
			return 0
		fi
	done < <(k8s_etcd_status_fields "$1")
	return 1
}

# Member id for this Kubernetes node. Match the node name or a client URL host.
# A shorter address must not match inside a longer one.
k8s_etcd_member_id() {
	local members="$1" node="$2" addrs="$3"
	local id status name clients learner count=0 found="" addr matched short
	short="${node%%.*}"
	while IFS=$'\t' read -r id status name clients learner; do
		[[ "$learner" == "true" || "$status" != "started" ]] && continue
		matched=0
		if [[ "$name" == "$node" || "$name" == "$short" ]]; then
			matched=1
		fi
		while IFS= read -r addr; do
			[[ -n "$addr" ]] || continue
			case "$clients" in
			*"://$addr:"* | *"://$addr/"*) matched=1 ;;
			esac
		done <"$addrs"
		if [[ "$matched" -eq 1 ]]; then
			count=$((count + 1))
			found="$id"
		fi
	done <"$members"
	[[ "$count" -eq 1 ]] || return 1
	printf '%s' "$found"
}

# Another healthy voting member that can take leadership.
k8s_etcd_transferee() {
	local statusf="$1" members="$2" target="$3"
	local ep id leader learner err mid mstatus mlearner
	while IFS=$'\t' read -r ep id leader learner err; do
		[[ "$id" == "$target" || "$learner" == "true" || -n "$err" ]] && continue
		while IFS=$'\t' read -r mid mstatus _ _ mlearner; do
			if [[ "$mid" == "$id" && "$mstatus" == "started" && "$mlearner" != "true" ]]; then
				printf '%s' "$id"
				return 0
			fi
		done <"$members"
	done < <(k8s_etcd_status_fields "$statusf")
	return 1
}

k8s_etcd_connect() {
	local ca cert key urls url
	K8S_ETCD_ARGS=()
	if ! unit_loaded etcd.service; then
		return 1
	fi
	k8s_etcd_collect
	ca="$(k8s_etcd_field trusted-ca-file ETCD_TRUSTED_CA_FILE ca)"
	cert="$(k8s_etcd_field cert-file ETCD_CERT_FILE cert)"
	key="$(k8s_etcd_field key-file ETCD_KEY_FILE key)"
	urls="$(k8s_etcd_field listen-client-urls ETCD_LISTEN_CLIENT_URLS urls)"
	if [[ -z "$ca" || -z "$cert" || -z "$key" || -z "$urls" ]]; then
		return 1
	fi
	while IFS= read -r url; do
		url="${url//[[:space:]]/}"
		[[ "$url" == http://* || "$url" == https://* ]] || continue
		if sudo /usr/local/bin/etcdctl --endpoints="$url" --cacert="$ca" --cert="$cert" --key="$key" \
			endpoint health >/dev/null 2>&1; then
			K8S_ETCD_ARGS=(--endpoints="$url" --cacert="$ca" --cert="$cert" --key="$key")
			return 0
		fi
	done < <(printf '%s\n' "$urls" | tr ',' '\n')
	return 1
}

k8s_etcd_cmd() {
	sudo /usr/local/bin/etcdctl "${K8S_ETCD_ARGS[@]}" "$@"
}

k8s_etcd_cluster_health() {
	local out="$ARTIFACT_DIR/etcd-cluster-health.txt"
	if ! k8s_etcd_cmd endpoint health --cluster >"$out" 2>"$ARTIFACT_DIR/etcd-cluster-health.err" || [[ ! -s "$out" ]]; then
		note_block "etcd cluster health check failed. See etcd-cluster-health.txt and etcd-cluster-health.err"
		return 1
	fi
	note_pass "all discovered etcd endpoints are healthy"
}

k8s_etcd_leader_info() {
	local status="$ARTIFACT_DIR/etcd-status.txt" summary=""
	if k8s_etcd_cmd endpoint status --cluster -w table >"$status" 2>"$ARTIFACT_DIR/etcd-status.err"; then
		# A loopback listener may differ from the advertised client URLs.
		summary="$(k8s_etcd_status_fields "$status" | awk -F '\t' -v urls=",$1," '
			$3 == "true" { leaders[$2] = 1; endpoint = $1 }
			index(urls, "," $1 ",") {
				if ($3 == "true") role = "leader"
				else if ($4 == "true") role = "learner"
				else if ($3 == "false" && $4 == "false") role = "follower"
			}
			END {
				if (length(leaders) == 1) printf "%s (local role: %s)", endpoint, role ? role : "unknown"
			}
		')"
	fi
	info "etcd leader: ${summary:-unknown (see etcd-status.txt and etcd-status.err)}"
}

# Client URLs of voting members whose last status had no error.
# etcdctl move-leader searches only the endpoints it was given, and it
# stops if one of those endpoints fails. The local admin endpoint is not
# enough when another member is the leader.
k8s_etcd_voter_endpoints() {
	local ep id leader learner err out=""
	while IFS=$'\t' read -r ep id leader learner err; do
		[[ "$learner" == "true" || -n "$err" ]] && continue
		[[ "$ep" == http://* || "$ep" == https://* ]] || continue
		if [[ -n "$out" ]]; then
			out="$out,$ep"
		else
			out="$ep"
		fi
	done < <(k8s_etcd_status_fields "$1")
	[[ -n "$out" ]] || return 1
	printf '%s' "$out"
}

# Same certs as the local connection, with an explicit endpoint list.
k8s_etcd_cmd_at() {
	local eps="$1" arg
	shift
	local out=()
	for arg in "${K8S_ETCD_ARGS[@]}"; do
		if [[ "$arg" == --endpoints=* ]]; then
			out+=(--endpoints="$eps")
		else
			out+=("$arg")
		fi
	done
	sudo /usr/local/bin/etcdctl "${out[@]}" "$@"
}

# Names of other control-plane nodes that are already unschedulable.
k8s_other_cordoned_masters() {
	local node="$1" sel name unsched
	: >"$ARTIFACT_DIR/k8s-control-plane.txt"
	for sel in node-role.kubernetes.io/control-plane node-role.kubernetes.io/master; do
		k8s_kubectl get nodes -l "$sel" \
			-o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.unschedulable}{"\n"}{end}' \
			>>"$ARTIFACT_DIR/k8s-control-plane.txt" 2>>"$ARTIFACT_DIR/k8s-nodes.err" || return 2
	done
	sort -u "$ARTIFACT_DIR/k8s-control-plane.txt" -o "$ARTIFACT_DIR/k8s-control-plane.txt" || return 2
	while IFS=$'\t' read -r name unsched; do
		[[ -n "$name" && "$name" != "$node" && "$unsched" == "true" ]] || continue
		printf '%s' "$name"
		return 0
	done <"$ARTIFACT_DIR/k8s-control-plane.txt"
	return 1
}

# Snapshot this member, then move leadership away when the target leads.
# A failure returns 1 and the caller does not drain.
k8s_prepare_master_etcd() {
	local node="$1" free why snapdir db hash leader member transferee now alarms
	local wait_n=0 eps leader_ep="" row_ep row_id status_bin
	if ! k8s_etcd_connect; then
		note_block "could not read a healthy etcd client endpoint. $node was not drained."
		return 1
	fi
	k8s_etcd_cluster_health || return 1
	if ! k8s_etcd_cmd endpoint status --cluster -w table \
		>"$ARTIFACT_DIR/etcd-status.txt" 2>"$ARTIFACT_DIR/etcd-status.err"; then
		why="$(k8s_log_line "$ARTIFACT_DIR/etcd-status.err")"
		note_block "etcd endpoint status failed${why:+: $why}. $node was not drained."
		return 1
	fi
	if ! k8s_etcd_cmd member list -w table \
		>"$ARTIFACT_DIR/etcd-members.txt" 2>"$ARTIFACT_DIR/etcd-members.err"; then
		why="$(k8s_log_line "$ARTIFACT_DIR/etcd-members.err")"
		note_block "etcd member list failed${why:+: $why}. $node was not drained."
		return 1
	fi
	if ! alarms="$(k8s_etcd_cmd alarm list 2>"$ARTIFACT_DIR/etcd-alarms.err")"; then
		why="$(k8s_log_line "$ARTIFACT_DIR/etcd-alarms.err")"
		note_block "etcd alarm list failed${why:+: $why}. $node was not drained."
		return 1
	fi
	printf '%s\n' "$alarms" >"$ARTIFACT_DIR/etcd-alarms.txt"
	if [[ -n "${alarms//[[:space:]]/}" ]]; then
		note_block "etcd has an alarm: ${alarms:0:180}. $node was not drained."
		return 1
	fi
	k8s_etcd_status_fields "$ARTIFACT_DIR/etcd-status.txt" >"$ARTIFACT_DIR/etcd-status-fields.txt"
	# Field 4 is the learner flag. Field 5 is the endpoint error.
	if awk -F'\t' '$4 != "true" && $5 != "" { found = 1 } END { exit !found }' \
		"$ARTIFACT_DIR/etcd-status-fields.txt"; then
		note_block "an etcd voter is unhealthy. $node was not drained."
		return 1
	fi
	if ! k8s_kubectl get node "$node" -o jsonpath='{range .status.addresses[*]}{.address}{"\n"}{end}' \
		>"$ARTIFACT_DIR/k8s-node-addresses.txt" 2>>"$ARTIFACT_DIR/k8s-nodes.err"; then
		note_block "could not read addresses for $node. It was not drained."
		return 1
	fi
	k8s_etcd_member_fields "$ARTIFACT_DIR/etcd-members.txt" >"$ARTIFACT_DIR/etcd-member-fields.txt"
	if ! member="$(k8s_etcd_member_id "$ARTIFACT_DIR/etcd-member-fields.txt" "$node" "$ARTIFACT_DIR/k8s-node-addresses.txt")"; then
		note_block "no single etcd member matches $node. $node was not drained."
		return 1
	fi
	leader="$(k8s_etcd_leader_id "$ARTIFACT_DIR/etcd-status.txt" || true)"
	if [[ -z "$leader" ]]; then
		note_block "etcd status has no leader. $node was not drained."
		return 1
	fi
	free="$(df -Pk /var/tmp | awk 'NR == 2 { print $4 }')"
	if [[ ! "$free" =~ ^[0-9]+$ || "$free" -lt 2097152 ]]; then
		note_block "/var/tmp has under 2 GiB free (${free:-unknown} KiB). etcd snapshot was not started. $node was not drained."
		return 1
	fi
	snapdir="$(mktemp -d "/var/tmp/va-etcd-$(hostname -s)-XXXXXXXX")" || {
		note_block "could not create the etcd snapshot directory. $node was not drained."
		return 1
	}
	db="$snapdir/snapshot.db"
	printf '%s\n' "$db" >"$ARTIFACT_DIR/etcd-snapshot-path.txt"
	if ! k8s_etcd_cmd snapshot save "$db" >"$ARTIFACT_DIR/etcd-snapshot-save.txt" 2>&1 ||
		! sudo /usr/bin/test -s "$db"; then
		why="$(k8s_log_line "$ARTIFACT_DIR/etcd-snapshot-save.txt")"
		note_block "etcd snapshot save failed${why:+: $why}. $node was not drained."
		return 1
	fi
	if [[ -x /usr/local/bin/etcdutl ]]; then
		status_bin=/usr/local/bin/etcdutl
	else
		status_bin=/usr/local/bin/etcdctl
	fi
	if ! sudo "$status_bin" snapshot status "$db" --write-out=table \
		>"$ARTIFACT_DIR/etcd-snapshot-status.txt" 2>"$ARTIFACT_DIR/etcd-snapshot-status.err"; then
		why="$(k8s_log_line "$ARTIFACT_DIR/etcd-snapshot-status.err")"
		note_block "etcd snapshot status failed${why:+: $why}. $node was not drained."
		return 1
	fi
	hash="$(sudo /usr/bin/sha256sum "$db" 2>"$ARTIFACT_DIR/etcd-snapshot-sha.err" | awk '{ print $1 }')"
	printf '%s\n' "$hash" >"$ARTIFACT_DIR/etcd-snapshot.sha256"
	if [[ ! "$hash" =~ ^[0-9a-f]{64}$ ]]; then
		note_block "etcd snapshot checksum failed. $node was not drained."
		return 1
	fi
	note_pass "etcd snapshot $db sha256 $hash"
	if [[ "$leader" != "$member" ]]; then
		note_pass "etcd leader $leader is not $node. Leadership was not moved."
		return 0
	fi
	if ! transferee="$(k8s_etcd_transferee "$ARTIFACT_DIR/etcd-status.txt" "$ARTIFACT_DIR/etcd-member-fields.txt" "$member")"; then
		note_block "etcd has no other healthy voter to lead. $node was not drained."
		return 1
	fi
	printf '%s\n' "$transferee" >"$ARTIFACT_DIR/etcd-leader-target.txt"
	if ! eps="$(k8s_etcd_voter_endpoints "$ARTIFACT_DIR/etcd-status.txt")"; then
		note_block "etcd has no healthy voter endpoint. $node was not drained."
		return 1
	fi
	leader_ep=""
	while IFS=$'\t' read -r row_ep row_id _ _ _; do
		[[ "$row_id" == "$member" ]] && leader_ep="$row_ep"
	done < <(k8s_etcd_status_fields "$ARTIFACT_DIR/etcd-status.txt")
	case ",$eps," in
	*",$leader_ep,"*) ;;
	*)
		note_block "etcd move-leader endpoints do not include the leader. $node was not drained."
		return 1
		;;
	esac
	printf '%s\n' "$eps" >"$ARTIFACT_DIR/etcd-move-leader-endpoints.txt"
	if ! k8s_etcd_cmd_at "$eps" move-leader "$transferee" >"$ARTIFACT_DIR/etcd-move-leader.txt" 2>&1; then
		why="$(k8s_log_line "$ARTIFACT_DIR/etcd-move-leader.txt")"
		note_block "etcd move-leader to $transferee failed${why:+: $why}. $node was not drained."
		return 1
	fi
	now=""
	while [[ "$wait_n" -lt 5 ]]; do
		if k8s_etcd_cmd endpoint status --cluster -w table \
			>"$ARTIFACT_DIR/etcd-status.txt" 2>"$ARTIFACT_DIR/etcd-status.err"; then
			now="$(k8s_etcd_leader_id "$ARTIFACT_DIR/etcd-status.txt" || true)"
			[[ -n "$now" && "$now" != "$member" ]] && break
		fi
		wait_n=$((wait_n + 1))
		[[ "$wait_n" -lt 5 ]] && sleep 2
	done
	if [[ -z "$now" || "$now" == "$member" ]]; then
		note_block "etcd leader is still $node after move-leader. $node was not drained."
		return 1
	fi
	note_pass "etcd leader moved from $member to $now"
}

# Cluster-wide evidence lets the operator inspect displaced pods on other nodes.
# Keep raw JSON too, including owners, conditions, volumes and deletion timestamps.
k8s_capture_pods() {
	local stage="$1"
	k8s_kubectl get pods -A -o wide >"$ARTIFACT_DIR/k8s-pods-$stage.txt" \
		2>"$ARTIFACT_DIR/k8s-pods-$stage.err" || return 1
	k8s_kubectl get pods -A -o json >"$ARTIFACT_DIR/k8s-pods-$stage.json" \
		2>>"$ARTIFACT_DIR/k8s-pods-$stage.err"
}

# Return 1 for a failed query, 2 for a missing node or unexpected cordon state.
k8s_recovery_issues() {
	local nodes target fields pods
	nodes="$(k8s_kubectl get nodes --request-timeout=10s \
		-o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.conditions[?(@.type=="Ready")].status}{"\t"}{.spec.unschedulable}{"\n"}{end}')" || return 1
	target="$(awk -F '\t' -v node="$K8S_NODE" '$1 == node { print ($3 == "true" ? "cordoned" : "schedulable") }' <<<"$nodes")" || return 1
	if [[ -z "$target" ]]; then
		echo "target node $K8S_NODE is missing during $VA_PHASE"
		return 2
	fi
	if [[ "$VA_PHASE" == prepare && "$target" != cordoned ]]; then
		echo "$K8S_NODE is no longer cordoned after drain"
		return 2
	fi
	if [[ "$VA_PHASE" == resume && "$target" == cordoned ]]; then
		echo "$K8S_NODE was cordoned again during resume"
		return 2
	fi
	awk -F '\t' '$2 != "True" { print "node " $1 " is not Ready" }' <<<"$nodes" || return 1

	k8s_kubectl get pods -A --field-selector=status.phase=Pending --request-timeout=10s \
		-o jsonpath='{range .items[*]}{"Pending pod "}{.metadata.namespace}{"/"}{.metadata.name}{"\n"}{end}' || return 1

	# Kubernetes omits availableReplicas when the count is zero.
	k8s_kubectl get deployments -A --request-timeout=10s \
		-o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{" "}{.spec.replicas}{" "}{.status.availableReplicas}{"\n"}{end}' |
		awk '$3 + 0 < $2 { print "deployment " $1 " has " ($3 + 0) "/" $2 " replicas available" }' || return 1

	# Preserve empty fields for pods without a controller, Ready condition or annotations.
	fields='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{"\t"}'
	fields+='{.metadata.ownerReferences[?(@.controller==true)].kind}{"\t"}'
	fields+='{.status.phase}{"\t"}{.metadata.annotations.kubernetes\.io/config\.mirror}{"\t"}'
	fields+='{.status.conditions[?(@.type=="Ready")].status}{"\t"}{.metadata.deletionTimestamp}{"\n"}{end}'
	pods="$(k8s_kubectl get pods -A --field-selector="spec.nodeName=$K8S_NODE" --request-timeout=10s \
		-o jsonpath="$fields")" || return 1
	awk -F '\t' -v phase="$VA_PHASE" -v node="$K8S_NODE" '
		NF == 0 { next }
		phase == "prepare" {
			if ($2 != "DaemonSet" && $3 != "Succeeded" && $3 != "Failed" && $4 == "")
				print "pod " $1 " remains on " node " after drain"
			next
		}
		$2 == "DaemonSet" {
			found = 1
			if ($5 != "True" || $6 != "") print "DaemonSet pod " $1 " is unready or terminating"
		}
		END { if (phase == "resume" && !found) print "no DaemonSet pods found on " node }
	' <<<"$pods" || return 1
}

# Give replacement pods time to start. Only the final findings count as REVIEW.
k8s_check_recovery() {
	local deadline=$((SECONDS + 180)) waiting=false issues issue why rc
	local log="$ARTIFACT_DIR/k8s-recovery.err"
	while true; do
		issues="$(k8s_recovery_issues 2>"$log")"
		rc=$?
		if [[ "$rc" -eq 2 ]]; then
			note_block "$issues"
			return 0
		fi
		if [[ "$rc" -ne 0 ]]; then
			why="$(k8s_log_line "$log")"
			note_review "could not complete Kubernetes recovery checks${why:+: $why}. Check workloads manually."
			break
		fi
		if [[ -z "$issues" ]]; then
			note_pass "all nodes Ready, no Pending pods, deployments at desired availability"
			if [[ "$VA_PHASE" == prepare ]]; then
				note_pass "$K8S_NODE remains cordoned with no unexpected active pods"
			else
				note_pass "DaemonSet pods on $K8S_NODE are Ready"
			fi
			return 0
		fi
		((SECONDS + 10 <= deadline)) || break
		if ! $waiting; then
			info "waiting up to 3 minutes for Kubernetes recovery (${issues%%$'\n'*})"
			waiting=true
		fi
		sleep 10
	done
	while IFS= read -r issue; do
		[[ -z "$issue" ]] || note_review "$issue"
	done <<<"$issues"
}

# Same cordon and drain for a worker and a master. DaemonSets and static pods stay.
k8s_cordon_drain() {
	local node="$1" why unsched
	local drain_status=()
	if ! k8s_capture_pods before; then
		why="$(k8s_log_line "$ARTIFACT_DIR/k8s-pods-before.err")"
		note_review "could not save pod inventory before drain${why:+: $why}. Continuing; review workloads manually."
	fi
	if ! k8s_kubectl cordon "$node" >"$ARTIFACT_DIR/k8s-cordon.txt" 2>&1; then
		why="$(k8s_log_line "$ARTIFACT_DIR/k8s-cordon.txt")"
		note_block "kubectl cordon failed${why:+: $why}"
		return 0
	fi
	if ! unsched="$(k8s_unschedulable "$node")"; then
		note_block "could not verify cordon for $node. Drain was not run."
		return 0
	fi
	if [[ "$unsched" != "true" ]]; then
		note_block "$node is not SchedulingDisabled after cordon"
		return 0
	fi
	note_pass "$node is cordoned"
	info "draining $node. This can take up to 15 minutes."
	k8s_kubectl drain "$@" \
		2>&1 | tee "$ARTIFACT_DIR/k8s-drain.log"
	drain_status=("${PIPESTATUS[@]}")
	if ! printf 'drain_exit_code=%s\nlog_exit_code=%s\n' "${drain_status[0]}" "${drain_status[1]}" \
		>"$ARTIFACT_DIR/k8s-drain-exit.txt"; then
		note_block "could not save drain exit codes. $node stays cordoned."
	fi
	# Capture partial drains too, so a failed attempt remains reviewable.
	if ! k8s_capture_pods after; then
		why="$(k8s_log_line "$ARTIFACT_DIR/k8s-pods-after.err")"
		note_review "could not save pod inventory after drain${why:+: $why}. Review workloads manually."
	fi
	if [[ "${drain_status[0]}" -ne 0 ]]; then
		why="$(k8s_log_line "$ARTIFACT_DIR/k8s-drain.log")"
		note_block "kubectl drain failed (exit ${drain_status[0]})${why:+: $why}. $node stays cordoned."
		return 0
	fi
	if [[ "${drain_status[1]}" -ne 0 ]]; then
		note_block "kubectl drain completed, but saving its log failed. $node stays cordoned."
		return 0
	fi
	note_pass "cordon and drain completed for $node"
	info "pod inventories: $ARTIFACT_DIR/k8s-pods-{before,after}.{txt,json}"
	k8s_check_recovery
	info "verify critical services before dnf or reboot"
}

# Drain runs on a master. A worker is cordoned and drained from there.
# A control-plane node is snapshotted first, then leadership moves when
# that member leads. Static etcd and API pods stay.
k8s_prepare() {
	local why other rc
	local -a drain_args
	if ! k8s_kubectl get nodes >/dev/null 2>"$ARTIFACT_DIR/k8s-nodes.err"; then
		why="$(k8s_log_line "$ARTIFACT_DIR/k8s-nodes.err")"
		note_block "kubectl cannot list nodes from this host${why:+: $why}"
		info "run ./va-check.sh prepare --node ${TARGET_NODE} on a master"
		return 0
	fi
	k8s_resolve_node "$TARGET_NODE" || return 0
	drain_args=("$K8S_NODE" --ignore-daemonsets --timeout=15m)
	if $DELETE_EMPTYDIR_DATA; then
		drain_args+=(--delete-emptydir-data)
		info "drain may discard emptyDir data for all evicted pods on $K8S_NODE"
	fi
	# Check kubectl's pod filters before cordoning or moving etcd leadership.
	if ! k8s_kubectl drain "${drain_args[@]}" --dry-run=client >"$ARTIFACT_DIR/k8s-drain-preflight.log" 2>&1; then
		cat "$ARTIFACT_DIR/k8s-drain-preflight.log" >&2
		note_block "drain preflight failed for $K8S_NODE. See k8s-drain-preflight.log"
		return 0
	fi
	k8s_control_plane "$K8S_NODE"
	rc=$?
	if [[ "$rc" -ne 0 && "$rc" -ne 1 ]]; then
		why="$(k8s_log_line "$ARTIFACT_DIR/k8s-nodes.err")"
		note_block "could not determine whether $K8S_NODE is a control-plane node${why:+: $why}. It was not cordoned or drained."
		return 0
	fi
	if [[ "$rc" -eq 0 ]]; then
		other="$(k8s_other_cordoned_masters "$K8S_NODE")"
		rc=$?
		if [[ "$rc" -eq 0 ]]; then
			note_block "control-plane $other is already cordoned. Only one master is patched at a time. $K8S_NODE was not drained."
			return 0
		fi
		if [[ "$rc" -eq 2 ]]; then
			note_block "could not list control-plane nodes. $K8S_NODE was not drained."
			return 0
		fi
		k8s_prepare_master_etcd "$K8S_NODE" || return 0
	fi
	k8s_cordon_drain "${drain_args[@]}"
}

k8s_resume() {
	local why unsched
	if ! k8s_kubectl get nodes >/dev/null 2>"$ARTIFACT_DIR/k8s-nodes.err"; then
		why="$(k8s_log_line "$ARTIFACT_DIR/k8s-nodes.err")"
		note_block "kubectl cannot list nodes from this host${why:+: $why}"
		return 0
	fi
	k8s_resolve_node "$TARGET_NODE" || return 0
	k8s_resume_conditions "$K8S_NODE" || return 0
	if ! unsched="$(k8s_unschedulable "$K8S_NODE")"; then
		note_block "could not read scheduling state for $K8S_NODE. Uncordon was not run."
		return 0
	fi
	if [[ "$unsched" == "false" ]]; then
		note_pass "$K8S_NODE is already schedulable"
		k8s_check_recovery
		return 0
	fi
	if ! k8s_kubectl uncordon "$K8S_NODE" >"$ARTIFACT_DIR/k8s-uncordon.txt" 2>&1; then
		why="$(k8s_log_line "$ARTIFACT_DIR/k8s-uncordon.txt")"
		note_block "kubectl uncordon failed${why:+: $why}"
		return 0
	fi
	if ! unsched="$(k8s_unschedulable "$K8S_NODE")"; then
		note_block "could not verify scheduling state after uncordoning $K8S_NODE"
		return 0
	fi
	if [[ "$unsched" == "true" ]]; then
		note_block "$K8S_NODE is still unschedulable after uncordon"
		return 0
	fi
	note_pass "$K8S_NODE is uncordoned"
	k8s_check_recovery
}

# sudo is NOEXEC, so tar runs unprivileged and each service/file operation
# runs separately. Only the three runtime binaries go into /usr/local/bin.

k8s_containerd_block() {
	note_block "$*"
	exit 2
}

k8s_containerd_check_host() {
	local host file owner status pid
	host="$(hostname -s)"
	[[ "$host" == "${TARGET_NODE%%.*}" ]] ||
		k8s_containerd_block "local host $host does not match drained node $TARGET_NODE"
	[[ "$(uname -sm)" == "Linux x86_64" ]] || k8s_containerd_block "this release requires Linux x86_64"
	k8s_matches || k8s_containerd_block "kubelet.service is not installed"
	[[ "$(unit_exec_path containerd)" == "$bin/containerd" ]] ||
		k8s_containerd_block "containerd.service must run $bin/containerd"
	[[ "$(systemctl show containerd -p KillMode --value)" == process ]] ||
		k8s_containerd_block "expected KillMode=process to preserve running shims"
	sudo_ensure || k8s_containerd_block "sudo authentication failed"
	pid="$(systemctl show containerd -p MainPID --value)"
	[[ "$pid" =~ ^[1-9][0-9]*$ && "$(sudo readlink "/proc/$pid/exe")" == "$bin/containerd" ]] ||
		k8s_containerd_block "the running containerd executable differs from $bin/containerd"
	if sudo /usr/bin/test -r /etc/kubernetes/admin.conf; then
		k8s_resolve_node "$TARGET_NODE" || exit 2
		[[ "$(k8s_unschedulable "$K8S_NODE")" == true ]] ||
			k8s_containerd_block "could not verify that $K8S_NODE is cordoned"
	fi
	note_pass "operator confirmed drain and workload recovery for $TARGET_NODE"
	for file in "${files[@]}"; do
		[[ -f "$bin/$file" && -x "$bin/$file" && ! -L "$bin/$file" ]] ||
			k8s_containerd_block "expected a regular executable at $bin/$file"
		status=0
		owner="$(LC_ALL=C rpm -qf "$bin/$file" 2>&1)" || status=$?
		[[ "$status" == 1 && "$owner" == "file $bin/$file is not owned by any package" ]] ||
			k8s_containerd_block "cannot confirm standalone binary $file: $owner"
	done
}

k8s_containerd_version() {
	k8s_version "$1/containerd" "$ARTIFACT_DIR/$2" || return 1
	awk 'NR==1 {sub(/^v/, "", $3); print $3}' "$ARTIFACT_DIR/$2"
}

k8s_containerd_backup() {
	local file
	backup="$(sudo mktemp -d /root/containerd-backup-XXXXXXXX)"
	info "Recovery copies: $backup"
	write_artifact containerd-backup-path.txt "$backup"
	for file in "${files[@]}"; do
		sudo cp -a "$bin/$file" "$backup/"
		sudo cmp "$bin/$file" "$backup/$file"
		# Keep a verified recovery copy on the same filesystem for atomic rename.
		sudo cp -a "$backup/$file" "$stage/$file.old"
	done
	sudo cp -a /etc/containerd "$backup/config"
	sudo diff -qr /etc/containerd "$backup/config"
	sudo systemctl cat containerd --no-pager >"$unpack/containerd.service.txt"
	sudo install -m 0600 "$unpack/containerd.service.txt" "$backup/containerd.service.txt"
	note_pass "verified binary and configuration backup in $backup"
}

k8s_containerd_stage() {
	local release="containerd-$target-linux-amd64.tar.gz" file
	local archive="${1:-$HOME/$release}"
	[[ -f "$archive" && -f "$archive.sha256sum" ]] ||
		k8s_containerd_block "need $archive and its .sha256sum file"

	# Check the exact copy we extract and match the official one-line checksum.
	unpack="$(mktemp -d "$HOME/.containerd-unpack-XXXXXXXX")"
	cp -- "$archive" "$unpack/$release"
	(cd "$unpack" && sha256sum "$release") >"$ARTIFACT_DIR/containerd-archive.sha256"
	cmp -s -- "$archive.sha256sum" "$ARTIFACT_DIR/containerd-archive.sha256" ||
		k8s_containerd_block "checksum or release name mismatch for $release"
	tar -xzf "$unpack/$release" -C "$unpack" bin/containerd bin/containerd-shim-runc-v2 bin/ctr

	# On a repeat run compare the installed files without staging replacements.
	if [[ "$previous" != "$target" ]]; then
		stage="$(sudo mktemp -d "$bin/.containerd-stage-XXXXXXXX")"
		sudo install -o root -g root -m 0755 "$unpack/bin/"{containerd,containerd-shim-runc-v2,ctr} "$stage/"
	fi
	for file in "${files[@]}"; do
		sudo cmp -s "$unpack/bin/$file" "${stage:-$bin}/$file" ||
			k8s_containerd_block "$file differs from the verified release"
	done
}

# Verify the live runtime independently of writing the evidence files.
k8s_containerd_runtime_ready() {
	local expected="$1" socket=/run/containerd/containerd.sock
	unit_active containerd || return 1
	unit_active kubelet || return 1
	ctr_version="$(sudo "$bin/ctr" --address "$socket" --timeout 5s version)" || return 1
	awk -v v="$expected" '
		/^Server:/ { server=1 }
		server && $1=="Version:" { sub(/^v/, "", $2); ok=($2==v) }
		END { exit !ok }
	' <<<"$ctr_version" || return 1
	cri_version="$(sudo "$bin/crictl" --runtime-endpoint "unix://$socket" version)" || return 1
	awk -v v="$expected" '
		$1=="RuntimeName:" { name=$2 }
		$1=="RuntimeVersion:" { sub(/^v/, "", $2); version=$2 }
		END { exit !(name=="containerd" && version==v) }
	' <<<"$cri_version" || return 1
	cri_info="$(k8s_crictl_info "$bin/crictl" --runtime-endpoint "unix://$socket")"
}

k8s_containerd_save_evidence() {
	write_artifact "$1-ctr.txt" "$ctr_version"
	write_artifact "$1-crictl.txt" "$cri_version"
	write_artifact "$1-info.txt" "$cri_info"
}

k8s_containerd_stop() {
	local unit state
	for unit in kubelet containerd; do
		sudo systemctl stop "$unit" || return 1
		state="$(systemctl show "$unit" -p ActiveState --value)" || return 1
		[[ "$state" == inactive || "$state" == failed ]] || return 1
		[[ "$(systemctl show "$unit" -p MainPID --value)" == 0 ]] || return 1
		# Stopping an already failed unit can leave its start limit in effect.
		if [[ "$state" == failed ]]; then
			sudo systemctl reset-failed "$unit" || warn "could not reset $unit failure state"
		fi
	done
}

# Recovery must be able to restart both services even when evidence storage
# is full or the network plugin is still initializing.
k8s_containerd_start() {
	local expected="$1" attempt
	sudo systemctl start containerd || return 1
	sudo systemctl start kubelet || return 1
	for attempt in {1..10}; do
		k8s_containerd_runtime_ready "$expected" && return 0
		[[ "$attempt" == 10 ]] || sleep 2
	done
	return 1
}

k8s_containerd_rollback() {
	local file failed=0
	info "Restoring containerd $previous. Keep this node cordoned."
	if [[ "$recovery" == restore ]]; then
		k8s_containerd_stop || return 1
		for file in "${files[@]}"; do
			sudo mv -fT "$stage/$file.old" "$bin/$file" || failed=1
		done
		[[ "$failed" == 0 ]] || return 1
	fi
	k8s_containerd_start "$previous"
}

k8s_containerd_finish() {
	local rc="$1" file
	trap - EXIT
	# A closed output pipe must not interrupt rollback while logging the failure.
	trap '' HUP INT TERM PIPE
	set +e
	if [[ "$rc" != 0 && "$CHECK_BLOCK" == 0 ]]; then
		note_block "$step failed or was interrupted"
	fi
	if [[ -n "$recovery" ]]; then
		if k8s_containerd_rollback; then
			note_pass "containerd $previous binaries in place. Both services are active and CRI is ready."
		else
			note_block "could not verify recovery. Keep the node cordoned. Backup: $backup. Staging: $stage"
			stage=""
		fi
	fi
	if [[ -n "$stage" ]]; then
		for file in "${files[@]}"; do
			sudo rm -f "$stage/$file" "$stage/$file.old"
		done
		sudo rmdir "$stage" || note_review "check remaining staging files in $stage"
	fi
	[[ -z "$unpack" ]] || rm -rf -- "$unpack"
	summary_exit
	exit $?
}

# Keep the lock, signal handlers and strict error handling local to this action.
k8s_upgrade_containerd() (
	set -e
	bin=/usr/local/bin
	files=(containerd containerd-shim-runc-v2 ctr)
	target="$CONTAINERD_VERSION"
	backup="" stage="" unpack=""
	recovery=""
	step="containerd preflight"
	trap 'k8s_containerd_finish "$?"' EXIT
	trap 'exit 2' HUP INT TERM PIPE

	# A directory lock survives atomic renames and covers other login users.
	exec 9<"$bin"
	flock -n 9 || k8s_containerd_block "cannot acquire the containerd upgrade lock on $bin"
	k8s_containerd_check_host
	previous="$(k8s_containerd_version "$bin" containerd-before.txt)"
	if [[ ! "$previous" =~ ^2\.0\.(0|[1-9][0-9]*)$ ]] || ((${previous##*.} > ${target##*.})); then
		k8s_containerd_block "expected containerd 2.0.x at or below $target, found $previous"
	fi
	k8s_containerd_runtime_ready "$previous" ||
		k8s_containerd_block "services, ctr server, CRI version or runtime/network health did not match containerd $previous"
	k8s_containerd_save_evidence before
	step="containerd staging and checksum verification"
	k8s_containerd_stage "$@"
	if [[ "$previous" == "$target" ]]; then
		note_pass "containerd $target already installed and healthy. Services left running."
		exit 0
	fi
	[[ "$(k8s_containerd_version "$stage" containerd-staged-version.txt)" == "$target" ]] ||
		k8s_containerd_block "staged containerd does not report $target"
	sudo restorecon -n "$bin/containerd"
	note_pass "verified the archive and all three binaries for containerd $previous to $target"
	step="containerd backup"
	k8s_containerd_backup

	step="stopping kubelet and containerd"
	recovery=restart
	k8s_containerd_stop
	step="containerd binary replacement"
	recovery=restore
	for file in "${files[@]}"; do
		sudo mv -fT "$stage/$file" "$bin/$file"
		sudo restorecon "$bin/$file"
	done
	step="starting services and verifying containerd $target"
	k8s_containerd_start "$target"
	recovery=""
	step="saving evidence for the healthy containerd $target runtime"
	k8s_version "$bin/containerd" "$ARTIFACT_DIR/containerd-version.txt"
	k8s_containerd_save_evidence after
	note_pass "containerd $target installed and running, kubelet active, runtime and network ready"
)
