#!/usr/bin/env bash
# Run ShellCheck and shfmt on the scripts copied to a server,
# plus the hack helpers that install and run those checks.

set -eu -o pipefail

ROOT="$(git rev-parse --show-toplevel)"
cd "$ROOT"
export PATH="$ROOT/tmp/bin:$PATH"

scripts() {
	find va-check.sh lib.sh checks hack \( -name '*.sh' -o -name '*.bash' \) -type f | sort
}

require_tool() {
	command -v "$1" >/dev/null 2>&1 || {
		echo "missing $1. Run make tools." >&2
		exit 1
	}
}

cmd_shellcheck() {
	local file ret=0
	require_tool shellcheck
	while IFS= read -r file; do
		shellcheck -x -P SCRIPTDIR "$file" || ret=1
	done < <(scripts)
	return "$ret"
}

cmd_shfmt() {
	require_tool shfmt
	# -d prints a diff and exits 1 when a file is not formatted.
	# shellcheck disable=SC2046
	shfmt -d $(scripts)
}

cmd_fmt() {
	require_tool shfmt
	# shellcheck disable=SC2046
	shfmt -w $(scripts)
}

main() {
	case "${1:-}" in
	shellcheck) cmd_shellcheck ;;
	shfmt) cmd_shfmt ;;
	fmt) cmd_fmt ;;
	*)
		echo "usage: hack/lint.sh shellcheck|shfmt|fmt" >&2
		exit 2
		;;
	esac
}

main "$@"
