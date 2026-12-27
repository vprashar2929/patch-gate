#!/usr/bin/env bash
# Shared output, sudo, and artifact helpers for va-check.sh.
# Sourced, not executed. sudo on these hosts is NOEXEC for every command
# except dnf and zcat, so callers may sudo only a single binary.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	echo "source this file from va-check.sh" >&2
	exit 1
fi

CHECK_PASS=0
CHECK_REVIEW=0
CHECK_BLOCK=0
# Assigned by va-check.sh before role functions run.
# shellcheck disable=SC2034
ARTIFACT_DIR=""
# shellcheck disable=SC2034
PRE_DIR=""
# shellcheck disable=SC2034
VA_PHASE=""

# Keep labels readable with any terminal font and keep escapes out of logs.
print_label() {
	if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
		printf '  \033[1;%sm%s\033[0m' "$1" "$2"
	else
		printf '  %s' "$2"
	fi
}

header() {
	printf '\n'
	print_label 36 "$*"
	printf '\n  %s\n' '----------------------------------------------------------'
}

status_line() {
	local label
	printf -v label '%-8s' "[$2]"
	print_label "$1" "$label"
	printf '  %s\n' "$3"
}

info() { status_line 36 INFO "$*"; }
ok() { status_line 32 PASS "$*"; }
warn() { status_line 33 REVIEW "$*"; }
err() { status_line 31 BLOCK "$*"; }

note_pass() {
	CHECK_PASS=$((CHECK_PASS + 1))
	ok "$*"
	printf 'PASS\t%s\n' "$*" >>"$ARTIFACT_DIR/results.tsv"
}

note_review() {
	CHECK_REVIEW=$((CHECK_REVIEW + 1))
	warn "$*"
	printf 'REVIEW\t%s\n' "$*" >>"$ARTIFACT_DIR/results.tsv"
}

note_block() {
	CHECK_BLOCK=$((CHECK_BLOCK + 1))
	err "$*"
	printf 'BLOCK\t%s\n' "$*" >>"$ARTIFACT_DIR/results.tsv"
}

# Run a command and show it. The command's own failure is returned to the caller.
run_cmd() {
	echo "  > $*"
	"$@"
}

unit_loaded() {
	[[ "$(systemctl show "$1" -p LoadState --value 2>/dev/null || true)" == "loaded" ]]
}

unit_active() {
	systemctl is-active --quiet "$1"
}

# Both Consul and native Vault can run without the other role file installed.
check_consul_autopilot() {
	local base="$ARTIFACT_DIR/$1-autopilot" healthy tolerance error
	if ! timeout 30 /usr/bin/consul operator autopilot state >"$base.txt" 2>"$base.err"; then
		error="$(head -n 1 "$base.err" 2>/dev/null || true)"
		note_block "consul autopilot failed: ${error:-no error text}"
		return 0
	fi
	healthy="$(awk '/^Healthy:/ { print $2; exit }' "$base.txt")"
	tolerance="$(awk '/^Failure Tolerance:/ { print $3; exit }' "$base.txt")"
	if [[ "$healthy" == "true" && "$tolerance" =~ ^[0-9]+$ && "$tolerance" -ge 1 ]]; then
		note_pass "consul autopilot is healthy with failure tolerance $tolerance"
	else
		note_block "consul autopilot healthy=${healthy:-missing} failure tolerance=${tolerance:-missing}"
	fi
}

# First executable path from a unit's ExecStart. Empty if systemd has no path.
unit_exec_path() {
	systemctl show "$1" -p ExecStart --value 2>/dev/null |
		sed -n 's/.*path=\([^ ;]*\).*/\1/p' |
		head -n 1
}

docker_ps() {
	local fmt='{{.Names}} {{.Image}} {{.Status}} {{.Ports}}'
	if docker ps --format "$fmt" >/dev/null 2>&1; then
		docker ps --format "$fmt"
		return
	fi
	sudo docker ps --format "$fmt"
}

# sudo writes the timestamp when a command starts. It does not move that
# timestamp while the command is still running. The next sudo asks again.
# gitlab-backup create runs for hours, the prompt appears after the operator
# has left, and sudo then times out. Callers must not treat that timeout as
# a missing file.
#
# sudo_hold runs the command as a child of this shell and refreshes the
# timestamp from this same shell, so a tty ticket and a ppid ticket both
# still match the next sudo. The refresh is sudo of /usr/bin/true only.

SUDO_HOLD_LOST=0

sudo_ensure() {
	if sudo -n /usr/bin/true >/dev/null 2>"$ARTIFACT_DIR/sudo-keepalive.err"; then
		return 0
	fi
	info "Enter the sudo password now. It stays alive until the long commands have been checked."
	sudo -v
}

# State character from /proc, or empty when /proc has no such pid.
# A finished child stays a zombie until wait, and kill -0 is still true
# for a zombie, so the hold loop must notice state Z and then reap it.
sudo_proc_state() {
	local stat="$1" line
	line="$(cat "/proc/${stat}/stat" 2>/dev/null)" || {
		printf ''
		return 0
	}
	line="${line##*)}"
	printf '%s' "${line:1:1}"
}

# stdout goes to the first file, stderr to the second. Pass the same path
# twice to keep one combined log. -q leaves the output off the terminal.
sudo_hold() {
	local quiet=0
	if [[ "${1:-}" == "-q" ]]; then
		quiet=1
		shift
	fi
	local out="$1" err="$2"
	shift 2
	local cmd_pid="" tail_pid="" rc=0 waited=0 missed=0 use_tty=0 state=""
	SUDO_HOLD_LOST=0
	: >"$out"
	if [[ "$out" != "$err" ]]; then
		: >"$err"
	fi
	if { [[ -c /dev/tty ]] && : </dev/tty >/dev/null 2>&1; } 2>/dev/null; then
		use_tty=1
	fi
	if [[ "$use_tty" -eq 1 && "$out" == "$err" ]]; then
		"$@" </dev/tty >"$out" 2>&1 &
	elif [[ "$use_tty" -eq 1 ]]; then
		"$@" </dev/tty >"$out" 2>"$err" &
	elif [[ "$out" == "$err" ]]; then
		"$@" >"$out" 2>&1 &
	else
		"$@" >"$out" 2>"$err" &
	fi
	cmd_pid=$!
	if [[ "$quiet" -eq 0 ]]; then
		tail -n +1 -f --pid "$cmd_pid" "$out" &
		tail_pid=$!
	fi
	while true; do
		state="$(sudo_proc_state "$cmd_pid")"
		if [[ "$state" == "Z" ]]; then
			break
		fi
		if [[ -z "$state" ]]; then
			missed=$((missed + 1))
			if [[ "$missed" -ge 2 ]]; then
				break
			fi
		else
			missed=0
			waited=$((waited + 1))
			if [[ "$waited" -ge 30 && "$SUDO_HOLD_LOST" -eq 0 ]]; then
				waited=0
				if [[ "$use_tty" -eq 1 ]]; then
					sudo -n /usr/bin/true </dev/tty >/dev/null 2>>"$ARTIFACT_DIR/sudo-keepalive.err" || SUDO_HOLD_LOST=1
				else
					sudo -n /usr/bin/true >/dev/null 2>>"$ARTIFACT_DIR/sudo-keepalive.err" || SUDO_HOLD_LOST=1
				fi
			fi
		fi
		sleep 1
	done
	wait "$cmd_pid"
	rc=$?
	if [[ -n "$tail_pid" ]]; then
		wait "$tail_pid" 2>/dev/null || true
	fi
	return "$rc"
}

# 0 non-empty, 1 missing or empty, 2 sudo will not run without a password.
# sudo -n so an unattended check fails immediately instead of waiting out
# the password prompt and then blaming the file.
sudo_file_nonempty() {
	local file="$1"
	if sudo -n /usr/bin/test -s "$file" 2>"$ARTIFACT_DIR/sudo-test.err"; then
		return 0
	fi
	if grep -Eq 'password is required|timed out reading password|no tty present|a terminal is required' \
		"$ARTIFACT_DIR/sudo-test.err"; then
		return 2
	fi
	return 1
}

# Compare two sorted line files. Missing lines block. Added lines are review.
compare_line_sets() {
	local label="$1" pre_file="$2" post_file="$3"
	local missing="" added=""
	if ! missing="$(comm -23 "$pre_file" "$post_file")" ||
		! added="$(comm -13 "$pre_file" "$post_file")"; then
		note_block "could not compare $label"
		return 1
	fi
	if [[ -z "$missing" && -z "$added" ]]; then
		note_pass "$label unchanged"
		return 0
	fi
	if [[ -n "$missing" ]]; then
		note_block "$label missing since pre-check: $(printf '%s' "$missing" | tr '\n' ' ')"
	fi
	if [[ -n "$added" ]]; then
		note_review "$label added since pre-check: $(printf '%s' "$added" | tr '\n' ' ')"
	fi
}

write_artifact() {
	local name="$1"
	shift
	printf '%s\n' "$*" >"$ARTIFACT_DIR/$name"
}

summary_exit() {
	local level message
	header "Summary | $VA_PHASE"
	printf '  PASS %d    REVIEW %d    BLOCK %d\n' "$CHECK_PASS" "$CHECK_REVIEW" "$CHECK_BLOCK"
	if ((CHECK_BLOCK || CHECK_REVIEW)); then
		printf '\n'
		# Replay findings without counting them or appending to results.tsv again.
		while IFS=$'\t' read -r level message; do
			case "$level" in
			BLOCK) err "$message" ;;
			REVIEW) warn "$message" ;;
			esac
		done <"$ARTIFACT_DIR/results.tsv"
		printf '\n'
	fi
	printf '  Artifact  %s\n\n' "$ARTIFACT_DIR"
	if [[ "$CHECK_BLOCK" -gt 0 ]]; then
		case "$VA_PHASE" in
		post | resume | upgrade-containerd) err "Exit 2. Verify recovery before moving to the next host." ;;
		*) err "Exit 2. Resolve the failed checks before starting dnf." ;;
		esac
		return 2
	fi
	if [[ "$CHECK_REVIEW" -gt 0 ]]; then
		warn "Exit 1. Review the flagged checks before continuing."
		return 1
	fi
	ok "Exit 0. Checks passed."
	return 0
}
