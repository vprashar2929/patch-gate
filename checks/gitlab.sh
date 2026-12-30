#!/usr/bin/env bash
# GitLab Omnibus.
# Pre and post use runit sv. sv is a binary. Readiness uses the Workhorse
# socket: the public URL returns 404 unless the client IP is on the
# monitoring allowlist.
# backup is separate from pre. It sudo's the omnibus commands that write
# the three archives: registry pg_dump, gitlab-ctl backup-etc, then
# gitlab-backup create. It does not stop Puma or Sidekiq.
# gitlab-backup create runs for hours. sudo_hold keeps the timestamp alive
# until the archive is checked. A timed-out password is not a missing tar.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role gitlab "$@"
fi

gitlab_matches() {
	unit_loaded gitlab-runsvdir.service || [[ -d /opt/gitlab/service ]]
}

gitlab_collect() {
	gitlab_services
	gitlab_versions
	gitlab_schema_migrations
	gitlab_background_migrations
}

gitlab_services() {
	local sv="/opt/gitlab/embedded/bin/sv"
	local name down=""
	if unit_loaded gitlab-runsvdir.service; then
		if unit_active gitlab-runsvdir.service; then
			note_pass "gitlab-runsvdir.service is active"
		else
			note_block "gitlab-runsvdir.service is not active"
		fi
	fi
	if [[ ! -x "$sv" ]]; then
		note_block "gitlab sv binary is missing at $sv"
		return 0
	fi
	: >"$ARTIFACT_DIR/gitlab-sv.txt"
	while IFS= read -r name; do
		[[ -n "$name" ]] || continue
		# The redirect stays in this shell so the artifact is operator-owned.
		# shellcheck disable=SC2024
		sudo "$sv" status "/opt/gitlab/service/$name" >>"$ARTIFACT_DIR/gitlab-sv.txt" 2>&1 || true
	done < <(sudo ls /opt/gitlab/service 2>/dev/null || true)
	if [[ ! -s "$ARTIFACT_DIR/gitlab-sv.txt" ]]; then
		note_block "gitlab service directory produced no sv status"
		return 0
	fi
	down="$(grep -v '^run:' "$ARTIFACT_DIR/gitlab-sv.txt" || true)"
	if [[ -n "$down" ]]; then
		note_block "gitlab services not running: $(printf '%s' "$down" | tr '\n' ' ')"
	else
		note_pass "gitlab services are run"
	fi
	gitlab_readiness
}

gitlab_readiness() {
	local socket="/var/opt/gitlab/gitlab-workhorse/sockets/socket"
	local code why message deadline=$((SECONDS + 120))
	printf '%s\n' "http://localhost/-/readiness?all=1" >"$ARTIFACT_DIR/gitlab-url.txt"
	while true; do
		if sudo test -S "$socket"; then
			code="$(sudo curl --noproxy '*' --unix-socket "$socket" -sS -o /dev/null -w '%{http_code}' \
				--connect-timeout 5 --max-time 20 \
				'http://localhost/-/readiness?all=1' \
				2>"$ARTIFACT_DIR/gitlab-ready.err")" || code=""
			printf '%s\n' "$code" >"$ARTIFACT_DIR/gitlab-ready.code"
			if [[ "$code" == "200" ]]; then
				note_pass "gitlab readiness returned 200"
				return 0
			fi
			why="$(head -n 1 "$ARTIFACT_DIR/gitlab-ready.err" 2>/dev/null || true)"
			message="gitlab readiness returned ${code:-empty}${why:+: $why}"
		else
			message="gitlab workhorse socket is missing at $socket"
		fi
		if [[ "$VA_PHASE" != resume ]]; then
			note_review "$message"
			return 0
		fi
		if ((SECONDS >= deadline)); then
			note_block "$message"
			return 0
		fi
		sleep 5
	done
}

gitlab_versions() {
	local version
	if { version="$(rpm -q gitlab-ee)" || version="$(rpm -q gitlab-ce)"; } 2>"$ARTIFACT_DIR/gitlab-version.err" &&
		[[ "$version" =~ ^gitlab-(ee|ce)-[0-9] ]] && write_artifact gitlab-version.txt "$version"; then
		note_pass "GitLab package $version"
	else
		note_review "could not identify the installed GitLab EE or CE package"
	fi

	# Ask the running server. The packaged binary can be newer until restart.
	if version="$(timeout 30 sudo -u gitlab-psql /opt/gitlab/embedded/bin/psql -XAtw \
		-h /var/opt/gitlab/postgresql -p 5432 -d postgres -c 'SHOW server_version' \
		2>"$ARTIFACT_DIR/gitlab-postgresql-version.err")" &&
		[[ "$version" =~ ^[0-9]+\.[0-9]+ ]] && write_artifact gitlab-postgresql-version.txt "$version"; then
		note_pass "GitLab PostgreSQL running $version"
	else
		note_review "could not read the running GitLab PostgreSQL version. See gitlab-postgresql-version.err"
	fi
}

gitlab_schema_migrations() {
	local schema="$ARTIFACT_DIR/gitlab-migrations" schema_rc=0 reply
	# The migration endpoint is separate from /-/readiness?all=1.
	if sudo curl -q --noproxy '*' --unix-socket /var/opt/gitlab/gitlab-workhorse/sockets/socket \
		-sS --connect-timeout 5 --max-time 30 -w '\nHTTP %{http_code}\n' \
		http://localhost/health_check/migrations >"$schema.txt" 2>"$schema.err"; then
		reply="$(cat "$schema.txt")"
		if [[ "$reply" == $'success\nHTTP 200' || "$reply" == $'success\n\nHTTP 200' ]]; then
			note_pass "GitLab schema migrations are up (Workhorse)"
			return 0
		fi
	fi
	# A partial response can still contain an explicit failure.
	if grep -Eiq '^health_check failed|migrations are pending|PendingMigrationError' "$schema.txt"; then
		note_block "GitLab migration health check failed. See gitlab-migrations.txt"
		return 0
	fi

	info "GitLab migration endpoint inconclusive. Trying gitlab-rake."
	mv "$schema.txt" "$schema-health.txt"
	timeout 180 sudo /opt/gitlab/bin/gitlab-rake db:migrate:status >"$schema.txt" 2>>"$schema.err" || schema_rc=$?
	if grep -Eq '^[[:space:]]*down([[:space:]]|$)' "$schema.txt"; then
		note_block "GitLab has unapplied schema migrations. See gitlab-migrations.txt"
	elif ((schema_rc)); then
		note_review "could not check GitLab schema migrations. See gitlab-migrations.err"
	elif awk '$2 ~ /^[0-9]+$/ { rows++; if ($1 != "up") bad=1 } END { exit (!rows || bad) }' "$schema.txt"; then
		note_pass "GitLab schema migrations are up (Rake)"
	else
		note_review "unrecognized GitLab schema migration status. See gitlab-migrations.txt"
	fi
}

# Read only database names from the Linux package layout. Main and CI often
# share one database. Leave other layouts to GitLab's own Rake task.
gitlab_background_sql() {
	local databases db counts pending=0 failed=0 incomplete=0
	databases="$(sudo awk '
		/^production: *$/ { production++ }
		/^  [^ ]/ {
			if ($0 !~ /^  [a-zA-Z0-9_]+: *$/) exit 1
			sections++
			if ($1 == "main:") main++
		}
		$1 == "database:" {
			if (NF != 2 || $2 !~ /^[a-zA-Z0-9_-]+$/) exit 1
			names++
			if (!seen[$2]++) print $2
		}
		$1 == "host:" { gsub(/["\047]/, "", $2); if ($2 == "/var/opt/gitlab/postgresql") hosts++ }
		$1 == "port:" && $2 == "5432" { ports++ }
		END { if (production != 1 || main != 1 || names != sections || hosts != sections || ports != sections) exit 1 }
	' /var/opt/gitlab/gitlab-rails/etc/database.yml)" || {
		echo "Could not identify local GitLab databases in database.yml" >&2
		return 1
	}
	[[ -n "$databases" ]] || return 1

	# GitLab statuses 3 and 6 are finished and finalized. Status 4 is failed.
	while IFS= read -r db; do
		if counts="$(timeout 30 sudo -u gitlab-psql /opt/gitlab/embedded/bin/psql -XAtw \
			-h /var/opt/gitlab/postgresql -p 5432 -d "$db" -v ON_ERROR_STOP=1 \
			-c 'SELECT count(*) FILTER (WHERE status NOT IN (3,6) OR status IS NULL),
			           count(*) FILTER (WHERE status = 4) FROM batched_background_migrations')" &&
			[[ "$counts" =~ ^(0|[1-9][0-9]*)\|(0|[1-9][0-9]*)$ ]]; then
			pending=$((pending + BASH_REMATCH[1]))
			failed=$((failed + BASH_REMATCH[2]))
			printf '%s unfinished=%s failed=%s\n' "$db" "${counts%|*}" "${counts#*|}" >>"$1"
		else
			echo "Could not read background migrations for $db" >&2
			incomplete=1
		fi
	done <<<"$databases"

	# Never let a fallback erase evidence from a database we could read.
	if ((failed)); then
		echo "failed $failed"
	elif ((pending || !incomplete)); then
		echo "$pending"
	else
		return 1
	fi
}

gitlab_background_migrations() {
	local bg="$ARTIFACT_DIR/gitlab-background-migrations" pending bg_rc=0 source=PostgreSQL
	if ! pending="$(gitlab_background_sql "$bg.txt" 2>"$bg.err")"; then
		info "Local GitLab database check inconclusive. Trying gitlab-rake."
		source=Rake
		timeout 180 sudo /opt/gitlab/bin/gitlab-rake gitlab:background_migrations:list >"$bg.txt" 2>>"$bg.err" || bg_rc=$?
		pending="$(awk -F '[[:space:]]*[|][[:space:]]*' '
			$1 == "id" && $4 == "status" { header=1; next }
			/^[-|]+$/ || /^[[:space:]]*$/ { next }
			NF != 5 || $1 !~ /_[0-9]+$/ || !$4 { bad=1; next }
			{ rows++ }
			$4 == "failed" { failed=$1 }
			$4 != "finished" && $4 != "finalized" { pending++ }
			END {
				if (failed) print "failed " failed
				else if (pending) print pending
				else if (header && rows && !bad) print 0
			}
		' "$bg.txt")" || pending=""
	fi

	if [[ "$pending" == failed* ]]; then
		note_block "GitLab background migrations failed (${pending#failed }). See gitlab-background-migrations.txt"
	elif [[ "$VA_PHASE" == pre && "$pending" =~ ^[1-9] ]]; then
		note_block "Unfinished GitLab background migrations ($pending). See gitlab-background-migrations.txt"
	elif ((bg_rc)); then
		note_review "could not check GitLab background migrations. See gitlab-background-migrations.err"
	elif [[ -z "$pending" ]]; then
		note_review "unrecognized GitLab background migration status. See gitlab-background-migrations.txt"
	elif [[ "$pending" == 0 ]]; then
		note_pass "GitLab background migrations are complete ($source)"
	else
		note_review "Unfinished GitLab background migrations ($pending). See gitlab-background-migrations.txt"
	fi
}

# One log line for a failure note. Pass last to use the final line.
gitlab_log_line() {
	local line
	if [[ "${2:-}" == "last" ]]; then
		line="$(tail -n 1 "$1" 2>/dev/null || true)"
	else
		line="$(head -n 1 "$1" 2>/dev/null || true)"
	fi
	line="${line//$'\r'/}"
	line="${line//$'\t'/ }"
	printf '%s' "${line:0:180}"
}

# tar -tf exit status. The listing stays off the terminal and is removed
# after the line count. sudo_hold covers a large application archive.
gitlab_tar_entries() {
	local tar="$1" err="$2" list n
	list="$(mktemp "$ARTIFACT_DIR/tar-list.XXXXXX")"
	if ! sudo_hold -q "$list" "$err" sudo /usr/bin/tar -tf "$tar"; then
		rm -f "$list"
		printf '%s' ""
		return 1
	fi
	n="$(wc -l <"$list" | tr -d ' ')"
	rm -f "$list"
	if [[ -z "$n" || "$n" -eq 0 ]]; then
		printf '%s' ""
		return 1
	fi
	printf '%s' "$n"
}

gitlab_record_sha256() {
	local file="$1" out hash log="$ARTIFACT_DIR/gitlab-sha256.out" rc
	sudo_hold -q "$log" "$ARTIFACT_DIR/gitlab-backup.sha256.err" \
		sudo /usr/bin/sha256sum -- "$file"
	rc=$?
	if [[ "$rc" -ne 0 ]]; then
		if grep -Eq 'password is required|timed out reading password' \
			"$ARTIFACT_DIR/gitlab-backup.sha256.err"; then
			note_block "sudo credential expired before sha256 of $file. The file was not removed."
			return 0
		fi
		note_block "sha256 failed for $file"
		return 0
	fi
	out="$(head -n 1 "$log" 2>/dev/null || true)"
	hash="${out%% *}"
	if [[ "$hash" =~ ^[0-9a-f]{64}$ ]]; then
		printf '%s\n' "$out" >>"$ARTIFACT_DIR/gitlab-backup.sha256"
		note_pass "sha256 $hash $file"
		return 0
	fi
	note_block "sha256 failed for $file"
	return 0
}

# Registry metadata is not inside the application tar. Dump it first.
gitlab_backup_registry() {
	local id="$1"
	local dir="/var/opt/gitlab/va-db-${id}"
	local dump="$dir/registry.dump"
	local bin="/opt/gitlab/embedded/bin/pg_dump"
	local restore="/opt/gitlab/embedded/bin/pg_restore"
	local why n
	printf '%s\n' "$dump" >>"$ARTIFACT_DIR/gitlab-backup-paths.txt"
	if ! sudo /usr/bin/test -x "$bin"; then
		note_block "pg_dump is missing at $bin"
		return 0
	fi
	if sudo /usr/bin/test -e "$dir"; then
		note_block "registry backup directory already exists: $dir"
		return 0
	fi
	if ! sudo /usr/bin/mkdir -m 700 -- "$dir"; then
		note_block "could not create $dir"
		return 0
	fi
	if ! sudo /usr/bin/chown -- "$(id -un)" "$dir"; then
		note_block "could not give $dir to $(id -un)"
		return 0
	fi
	info "registry dump $dump"
	if ! sudo_hold -q "$dump" "$ARTIFACT_DIR/gitlab-registry.err" \
		sudo -u gitlab-psql "$bin" -w -h /var/opt/gitlab/postgresql -p 5432 -d registry -Fc; then
		why="$(gitlab_log_line "$ARTIFACT_DIR/gitlab-registry.err")"
		note_block "registry pg_dump failed${why:+: $why}"
		return 0
	fi
	if [[ ! -s "$dump" ]]; then
		note_block "registry dump is empty: $dump"
		return 0
	fi
	if ! sudo /usr/bin/test -x "$restore"; then
		note_block "pg_restore is missing at $restore"
		return 0
	fi
	if ! "$restore" --list "$dump" >"$ARTIFACT_DIR/gitlab-registry.list" 2>"$ARTIFACT_DIR/gitlab-registry-list.err"; then
		why="$(gitlab_log_line "$ARTIFACT_DIR/gitlab-registry-list.err")"
		note_block "registry dump failed pg_restore --list${why:+: $why}"
		return 0
	fi
	n="$(wc -l <"$ARTIFACT_DIR/gitlab-registry.list")"
	n="${n// /}"
	if [[ "$n" -eq 0 ]]; then
		note_block "registry dump list is empty: $dump"
		return 0
	fi
	note_pass "registry dump lists $n entries at $dump"
	gitlab_record_sha256 "$dump"
}

gitlab_backup_config() {
	local id="$1"
	local dir="/var/opt/gitlab/va-config-${id}"
	local bin="/opt/gitlab/bin/gitlab-ctl"
	local tar="" extra="" item n why rc
	printf '%s\n' "$dir" >>"$ARTIFACT_DIR/gitlab-backup-paths.txt"
	if ! sudo /usr/bin/test -x "$bin"; then
		note_block "gitlab-ctl is missing at $bin"
		return 0
	fi
	if sudo /usr/bin/test -e "$dir"; then
		note_block "config backup directory already exists: $dir"
		return 0
	fi
	if ! sudo /usr/bin/mkdir -m 700 -- "$dir"; then
		note_block "could not create $dir"
		return 0
	fi
	info "config backup $dir"
	sudo_hold "$ARTIFACT_DIR/gitlab-config.log" "$ARTIFACT_DIR/gitlab-config.log" \
		sudo "$bin" backup-etc --backup-path "$dir"
	rc=$?
	if [[ "$rc" -ne 0 ]]; then
		why="$(gitlab_log_line "$ARTIFACT_DIR/gitlab-config.log" last)"
		note_block "gitlab-ctl backup-etc failed (exit $rc)${why:+: $why}"
		return 0
	fi
	while IFS= read -r item; do
		[[ -n "$item" ]] || continue
		if [[ -n "$tar" ]]; then
			extra=1
			break
		fi
		tar="$item"
	done < <(sudo /usr/bin/find "$dir" -maxdepth 1 -type f -name 'gitlab_config_*.tar' -print | sort)
	if [[ -n "$extra" || -z "$tar" ]]; then
		note_block "gitlab-ctl backup-etc did not leave one tar in $dir"
		return 0
	fi
	n="$(gitlab_tar_entries "$tar" "$ARTIFACT_DIR/gitlab-config-tar.err")" || n=""
	if [[ -z "$n" ]]; then
		why="$(gitlab_log_line "$ARTIFACT_DIR/gitlab-config-tar.err")"
		note_block "config archive failed tar -tf${why:+: $why}"
		return 0
	fi
	note_pass "config archive lists $n entries at $tar"
	printf '%s\n' "$tar" >>"$ARTIFACT_DIR/gitlab-backup-paths.txt"
	gitlab_record_sha256 "$tar"
}

gitlab_backup_application() {
	local id="$1"
	local dir="/var/opt/gitlab/backups"
	local app="${dir}/${id}_gitlab_backup.tar"
	local bin="/opt/gitlab/bin/gitlab-backup"
	local n why rc
	printf '%s\n' "$app" >>"$ARTIFACT_DIR/gitlab-backup-paths.txt"
	if ! sudo /usr/bin/test -x "$bin"; then
		note_block "gitlab-backup is missing at $bin"
		return 0
	fi
	if ! sudo /usr/bin/test -d "$dir"; then
		note_block "gitlab backup directory is missing: $dir"
		return 0
	fi
	if sudo /usr/bin/test -e "$app"; then
		note_block "gitlab application backup already exists: $app"
		return 0
	fi
	info "application backup $app"
	info "gitlab-backup create can take hours. sudo is refreshed while it runs, so it does not ask again at the end."
	sudo_hold "$ARTIFACT_DIR/gitlab-app.log" "$ARTIFACT_DIR/gitlab-app.log" \
		sudo "$bin" create "BACKUP=$id"
	rc=$?
	if [[ "$rc" -ne 0 ]]; then
		why="$(gitlab_log_line "$ARTIFACT_DIR/gitlab-app.log" last)"
		note_block "gitlab-backup create failed (exit $rc)${why:+: $why}"
		return 0
	fi
	sudo_file_nonempty "$app"
	rc=$?
	if [[ "$rc" -eq 2 ]]; then
		note_block "sudo credential expired after gitlab-backup create. The archive was not removed: $app"
		return 0
	fi
	if [[ "$rc" -ne 0 ]]; then
		note_block "gitlab application backup is missing or empty: $app"
		return 0
	fi
	info "verifying application archive"
	n="$(gitlab_tar_entries "$app" "$ARTIFACT_DIR/gitlab-app-tar.err")" || n=""
	if [[ -z "$n" ]]; then
		why="$(gitlab_log_line "$ARTIFACT_DIR/gitlab-app-tar.err")"
		note_block "application archive failed tar -tf${why:+: $why}"
		return 0
	fi
	note_pass "application archive lists $n entries at $app"
	gitlab_record_sha256 "$app"
}

# Three copies: registry dump, config tar, then the application tar.
# A failed step does not skip the rest.
# Backup leaves service state alone. The application copy has no timeout.
gitlab_backup() {
	local id free
	id="va-$(hostname -s)-$(date -u +%Y%m%dT%H%M%SZ)"
	printf '%s\n' "$id" >"$ARTIFACT_DIR/gitlab-backup-id.txt"
	: >"$ARTIFACT_DIR/gitlab-backup-paths.txt"
	free="$(df -Pk /var | awk 'NR == 2 { print $4 }')"
	if [[ ! "$free" =~ ^[0-9]+$ || "$free" -lt 2097152 ]]; then
		note_block "/var has under 2 GiB free (${free:-unknown} KiB). Backup was not started."
		return 0
	fi
	note_pass "/var has $free KiB free"
	if ! sudo_ensure; then
		note_block "sudo credential was not accepted. Backup was not started."
		return 0
	fi
	info "backup id $id"
	info "registry    /var/opt/gitlab/va-db-${id}/registry.dump"
	info "config      /var/opt/gitlab/va-config-${id}"
	info "application /var/opt/gitlab/backups/${id}_gitlab_backup.tar"
	gitlab_backup_registry "$id"
	gitlab_backup_config "$id"
	gitlab_backup_application "$id"
}

gitlab_pre() {
	local counts
	gitlab_collect
	# A live server can have work. Show the source and counts without draining it.
	if counts="$(gitlab_sidekiq_counts pre)"; then
		note_pass "Sidekiq counts available ($counts)"
	else
		note_review "Could not verify Sidekiq counts. Check gitlab-sidekiq-pre.* before prepare."
	fi
}

gitlab_post() { gitlab_collect; }

# Single-node Linux package. Never take service names from an artifact.
GITLAB_APPS=(nginx gitlab-workhorse gitlab-kas puma registry sidekiq)
GITLAB_DEPS=(postgresql redis gitaly)

gitlab_require_state() {
	local expected="$1" name state
	shift
	for name in "$@"; do
		if ! state="$(sudo /opt/gitlab/embedded/bin/sv status "/opt/gitlab/service/$name")" ||
			[[ "$state" != "$expected: /opt/gitlab/service/$name:"* || "${state%%;*}" == *", want "* ]]; then
			note_block "GitLab expected $name $expected, got ${state:-no status}"
		fi
		printf '%s\n' "$state" >>"$ARTIFACT_DIR/gitlab-sv.txt"
	done
	((CHECK_BLOCK == 0))
}

gitlab_maintenance_baseline() {
	local name
	if ! grep -Fxq gitlab "$PRE_DIR/roles.txt"; then
		note_block "GitLab was not checked during pre"
		return 1
	fi
	for name in "${GITLAB_APPS[@]}" "${GITLAB_DEPS[@]}"; do
		if ! grep -q "^run: /opt/gitlab/service/$name:" "$PRE_DIR/gitlab-sv.txt"; then
			note_block "GitLab pre did not show $name running. Check the service layout."
			return 1
		fi
	done
	gitlab_require_state run "${GITLAB_DEPS[@]}"
}

gitlab_sidekiq_counts() {
	local base="$ARTIFACT_DIR/gitlab-sidekiq-$1" counts
	# The exporter reads Sidekiq::Stats from Redis even after Puma stops.
	# Keep only the counters we use, without per-job metrics.
	if curl -q --noproxy '*' -sS --connect-timeout 5 --max-time 15 -w '\nHTTP %{http_code}\n' \
		http://127.0.0.1:9168/sidekiq 2>"$base.err" |
		awk '/^sidekiq_(workers_size|jobs_enqueued_size|processes_size)([[:space:]]|[{])|^HTTP /' >"$base.txt" &&
		[[ "$(tail -n 1 "$base.txt")" == 'HTTP 200' ]]; then
		# Require unambiguous integer counters. Exporter timestamps are optional.
		awk -v stage="$1" '
			/^HTTP / { next }
			NF < 2 || NF > 3 || $2 !~ /^[0-9]+$/ || (NF == 3 && $3 !~ /^[0-9]+$/) { bad=1 }
			$1 ~ /[{]/ || seen[$1]++ { bad=1 }
			{ value[$1]=$2 }
			END {
				if (bad || !seen["sidekiq_workers_size"] || !seen["sidekiq_jobs_enqueued_size"]) exit 1
				if (stage != "after" && !(value["sidekiq_processes_size"] > 0)) exit 1
				print "exporter busy=" value["sidekiq_workers_size"] " enqueued=" value["sidekiq_jobs_enqueued_size"]
			}
		' "$base.txt"
		return
	fi

	# A truncated scrape must not hide a busy queue behind a fallback.
	if grep -q '^sidekiq_' "$base.txt"; then
		return 1
	fi
	# Sidekiq can log its Redis connection to stdout before printing the counts.
	counts="$(timeout 180 sudo /opt/gitlab/bin/gitlab-rails runner \
		'require "sidekiq/api"; s = Sidekiq::Stats.new; puts "busy=#{s.workers_size} enqueued=#{s.enqueued}"' \
		2>>"$base.err" | grep -Ex 'busy=[0-9]+ enqueued=[0-9]+')" || return 1
	[[ "$counts" != *$'\n'* ]] || return 1
	printf 'Rails %s\n' "$counts"
}

gitlab_sidekiq_idle() {
	local counts
	if ! counts="$(gitlab_sidekiq_counts "$1")"; then
		note_block "No reliable Sidekiq counts. Check gitlab-sidekiq-$1.*"
		return 1
	fi
	if [[ "${counts#* }" != "busy=0 enqueued=0" ]]; then
		note_block "Sidekiq $counts. Drain jobs before backup."
		return 1
	fi
	if ! note_pass "Sidekiq $1 shutdown ($counts)"; then
		note_block "Could not record Sidekiq counts in results.tsv"
		return 1
	fi
}

gitlab_prepare() {
	local name
	gitlab_maintenance_baseline || return 0
	gitlab_require_state run "${GITLAB_APPS[@]}" || return 0
	gitlab_sidekiq_idle before || return 0
	for name in "${GITLAB_APPS[@]}"; do
		if ! sudo /opt/gitlab/embedded/bin/sv -w 60 stop "/opt/gitlab/service/$name"; then
			note_block "Could not stop GitLab $name"
			break
		fi
	done
	# A job can enter the queue while the application services are stopping.
	((CHECK_BLOCK)) || gitlab_sidekiq_idle after
	printf '\nAfter stop attempts\n' >>"$ARTIFACT_DIR/gitlab-sv.txt"
	gitlab_require_state down "${GITLAB_APPS[@]}"
	gitlab_require_state run "${GITLAB_DEPS[@]}"
	if ((CHECK_BLOCK == 0)); then
		note_pass "GitLab application services stopped. PostgreSQL, Redis and Gitaly are running."
	else
		info "Do not start backup. Inspect gitlab-sv.txt and use resume to restore services before retrying."
	fi
}

gitlab_resume() {
	local i name
	gitlab_maintenance_baseline || return 0
	# sv start leaves services already started by the RPM running.
	for ((i = ${#GITLAB_APPS[@]} - 1; i >= 0; i--)); do
		name="${GITLAB_APPS[i]}"
		if ! sudo /opt/gitlab/embedded/bin/sv -w 60 start "/opt/gitlab/service/$name"; then
			note_block "Could not start GitLab $name. Check gitlab-sv.txt before retrying."
			break
		fi
	done
	if ((CHECK_BLOCK == 0)); then
		info "Waiting for GitLab readiness"
		gitlab_readiness
	fi
	printf '\nAfter start attempts\n' >>"$ARTIFACT_DIR/gitlab-sv.txt"
	gitlab_require_state run "${GITLAB_APPS[@]}" "${GITLAB_DEPS[@]}"
}
