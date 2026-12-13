#!/usr/bin/env bash
# Generic host checks used on every server before and after a manual dnf reboot.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	echo "Run va-check.sh pre, or va-check.sh post <artifact>." >&2
	exit 1
fi

host_capture() {
	local blocks="$CHECK_BLOCK"
	{
		echo "hostname $(hostname -s)"
		echo "fqdn $(hostname -f 2>/dev/null || hostname)"
		ip -br -4 address 2>/dev/null || ip -4 addr show
	} >"$ARTIFACT_DIR/identity.txt" || note_block "could not capture host identity"

	uname -r >"$ARTIFACT_DIR/kernel.txt" || note_block "could not read kernel version"
	cat /proc/sys/kernel/random/boot_id >"$ARTIFACT_DIR/boot_id" || note_block "could not read boot id"
	if [[ -r /etc/redhat-release ]]; then
		cat /etc/redhat-release >"$ARTIFACT_DIR/os-release.txt"
	else
		uname -s >"$ARTIFACT_DIR/os-release.txt"
	fi

	df -Pk / /var /boot >"$ARTIFACT_DIR/df.txt" 2>"$ARTIFACT_DIR/df.err" ||
		note_block "could not read disk usage. See df.err"

	systemctl --failed --no-legend --plain --no-pager 2>"$ARTIFACT_DIR/failed-units.err" |
		awk '$1 != "ds_agent.service" { print }' |
		sort >"$ARTIFACT_DIR/failed-units.txt" || note_block "could not list failed units. See failed-units.err"

	ss -H -lnt 2>"$ARTIFACT_DIR/listeners.err" |
		awk '{ print $1, $4 }' |
		sort -u >"$ARTIFACT_DIR/listeners.txt" || note_block "could not list TCP listeners. See listeners.err"

	if systemctl is-active --quiet chronyd; then
		echo active >"$ARTIFACT_DIR/chronyd.txt"
	else
		echo inactive >"$ARTIFACT_DIR/chronyd.txt"
	fi
	[[ "$CHECK_BLOCK" -eq "$blocks" ]]
}

host_judge_disk() {
	local verdict
	verdict="$(awk '
		NR == 1 { next }
		{
			avail = $4 + 0
			use = $5
			gsub(/%/, "", use)
			use = use + 0
			mount = $6
			if ((mount == "/" || mount == "/var") && avail < 2097152)
				print "BLOCK " mount " has under 2 GiB free"
			else if (mount == "/boot" && avail < 102400)
				print "BLOCK /boot has under 100 MiB free"
			else if ((mount == "/" || mount == "/var" || mount == "/boot") && use >= 90)
				print "REVIEW " mount " is " use "% full"
			else
				print "PASS " mount " has " avail " KiB free (" use "% used)"
		}
	' "$ARTIFACT_DIR/df.txt")" || verdict=""
	if [[ -z "$verdict" ]]; then
		note_block "could not evaluate disk usage"
		return 0
	fi
	local line kind rest
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		kind="${line%% *}"
		rest="${line#* }"
		case "$kind" in
		PASS) note_pass "disk $rest" ;;
		REVIEW) note_review "disk $rest" ;;
		BLOCK) note_block "disk $rest" ;;
		*) note_review "disk $line" ;;
		esac
	done <<<"$verdict"
}

host_judge_common() {
	local kernel boot chrony
	kernel="$(cat "$ARTIFACT_DIR/kernel.txt")"
	boot="$(cat "$ARTIFACT_DIR/boot_id")"
	if [[ -z "$kernel" || -z "$boot" ]]; then
		note_block "missing kernel version or boot id"
		return 0
	fi
	note_pass "kernel $kernel"
	note_pass "boot id $boot"
	host_judge_disk
	if [[ -s "$ARTIFACT_DIR/failed-units.txt" ]]; then
		note_review "failed units present: $(tr '\n' ' ' <"$ARTIFACT_DIR/failed-units.txt")"
	else
		note_pass "no failed units besides ds_agent.service"
	fi
	chrony="$(cat "$ARTIFACT_DIR/chronyd.txt")"
	if [[ "$chrony" == "active" ]]; then
		note_pass "chronyd is active"
	else
		note_review "chronyd is not active"
	fi
	note_pass "listeners saved ($(wc -l <"$ARTIFACT_DIR/listeners.txt" | tr -d ' ') sockets)"
}

# Ports from 30000 up are saved and not compared. The kernel ephemeral range
# starts at 32768, and a process can bind a fresh port just below that when
# it starts. The same host can come back with a different set. Service ports
# used by the roles sit below 30000, and a missing one still blocks.
host_service_listeners() {
	local src="$1" dest="$2"
	awk '
		{
			n = split($2, parts, ":")
			port = parts[n] + 0
			if (port < 30000) print
		}
	' "$src" | sort -u >"$dest"
}

host_pre() {
	header "Host"
	host_capture || return 0
	host_judge_common
}

host_post() {
	header "Host"
	host_capture || return 0
	local pre_boot post_boot pre_kernel post_kernel
	pre_boot="$(tr -d '[:space:]' <"$PRE_DIR/boot_id")"
	post_boot="$(tr -d '[:space:]' <"$ARTIFACT_DIR/boot_id")"
	pre_kernel="$(tr -d '[:space:]' <"$PRE_DIR/kernel.txt")"
	post_kernel="$(tr -d '[:space:]' <"$ARTIFACT_DIR/kernel.txt")"
	if [[ -z "$pre_boot" || -z "$post_boot" ]]; then
		note_block "missing boot id. Cannot verify reboot."
	elif [[ "$pre_boot" == "$post_boot" ]]; then
		note_block "boot id did not change. This host has not rebooted since the pre-check."
	else
		note_pass "boot id changed"
	fi
	if [[ -z "$pre_kernel" || -z "$post_kernel" ]]; then
		note_block "missing kernel version"
	elif [[ "$pre_kernel" == "$post_kernel" ]]; then
		note_pass "kernel still $post_kernel"
	else
		note_pass "kernel changed from $pre_kernel to $post_kernel"
	fi
	host_judge_disk
	if [[ -s "$ARTIFACT_DIR/failed-units.txt" ]]; then
		local new_failed
		if ! new_failed="$(comm -13 "$PRE_DIR/failed-units.txt" "$ARTIFACT_DIR/failed-units.txt")"; then
			note_block "could not compare failed units"
		elif [[ -n "$new_failed" ]]; then
			note_block "new failed units: $(printf '%s' "$new_failed" | tr '\n' ' ')"
		else
			note_pass "failed units are the same as the pre-check"
		fi
	else
		note_pass "no failed units besides ds_agent.service"
	fi
	if ! host_service_listeners "$PRE_DIR/listeners.txt" "$ARTIFACT_DIR/listeners-service-pre.txt" ||
		! host_service_listeners "$ARTIFACT_DIR/listeners.txt" "$ARTIFACT_DIR/listeners-service.txt"; then
		note_block "could not read service listeners for comparison"
		return 0
	fi
	if declare -F haproxy_defer_masked_listeners >/dev/null && want_role haproxy; then
		haproxy_defer_masked_listeners "$ARTIFACT_DIR/listeners-service-pre.txt" "$ARTIFACT_DIR/listeners-service.txt" || return 0
	fi
	compare_line_sets "service listeners" \
		"$ARTIFACT_DIR/listeners-service-pre.txt" \
		"$ARTIFACT_DIR/listeners-service.txt"
	if [[ "$(cat "$ARTIFACT_DIR/chronyd.txt")" == "active" ]]; then
		note_pass "chronyd is active"
	else
		note_review "chronyd is not active"
	fi
}
