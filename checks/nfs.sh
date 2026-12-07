#!/usr/bin/env bash
# NFS exports. A running nfs-server unit is not enough: that unit can be
# enabled on hosts that export nothing. This role runs only when exportfs
# shows a real export.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role nfs "$@"
fi

nfs_matches() {
	sudo exportfs -v >"$ARTIFACT_DIR/nfs-exports-probe.txt" 2>/dev/null || true
	[[ -s "$ARTIFACT_DIR/nfs-exports-probe.txt" ]]
}

nfs_collect() {
	sudo exportfs -v >"$ARTIFACT_DIR/nfs-exports.txt" 2>"$ARTIFACT_DIR/nfs-exports.err" || {
		note_block "exportfs failed"
		return 0
	}
	sort -o "$ARTIFACT_DIR/nfs-exports.txt" "$ARTIFACT_DIR/nfs-exports.txt"
	note_pass "nfs exports saved ($(wc -l <"$ARTIFACT_DIR/nfs-exports.txt" | tr -d ' ') lines)"
}

nfs_pre() { nfs_collect; }

nfs_post() {
	nfs_collect
	if [[ -f "$PRE_DIR/nfs-exports.txt" ]]; then
		compare_line_sets "nfs exports" "$PRE_DIR/nfs-exports.txt" "$ARTIFACT_DIR/nfs-exports.txt"
	fi
}
