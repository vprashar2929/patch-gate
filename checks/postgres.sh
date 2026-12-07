#!/usr/bin/env bash
# Local PostgreSQL installed as a systemd unit.
# GitLab's embedded database is not this unit and is checked by gitlab.sh.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role postgres "$@"
fi

postgres_matches() {
	systemctl list-units --type=service --all --no-legend 'postgresql*' 2>/dev/null | grep -q .
}

postgres_collect() {
	local unit
	unit="$(systemctl list-units --type=service --all --no-legend 'postgresql*' 2>/dev/null | awk '{ print $1; exit }')"
	[[ -n "$unit" ]] || {
		note_block "postgresql unit disappeared"
		return 0
	}
	if unit_active "$unit"; then
		note_pass "$unit is active"
	else
		note_block "$unit is not active"
		return 0
	fi
	local psql
	psql="$(command -v psql 2>/dev/null || true)"
	if [[ -z "$psql" && -x /usr/pgsql-17/bin/psql ]]; then
		psql="/usr/pgsql-17/bin/psql"
	fi
	[[ -n "$psql" ]] || psql="/usr/bin/psql"
	if sudo -u postgres "$psql" -tAc 'SELECT 1' >"$ARTIFACT_DIR/postgres-select.txt" 2>"$ARTIFACT_DIR/postgres-select.err"; then
		if grep -q '^1$' "$ARTIFACT_DIR/postgres-select.txt"; then
			note_pass "postgres accepted SELECT 1"
		else
			note_block "postgres SELECT 1 returned unexpected output"
		fi
	else
		note_block "postgres SELECT 1 failed"
	fi
}

postgres_pre() { postgres_collect; }
postgres_post() { postgres_collect; }
