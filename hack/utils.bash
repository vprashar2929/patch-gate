# Shared output for hack/tools.sh. Sourced, not executed.

info() {
	echo "  $* " >&2
}

ok() {
	echo "  ok    $*" >&2
}

fail() {
	echo "  fail  $*" >&2
}

header() {
	echo >&2
	echo "  $*" >&2
	printf '%.0s-' $(seq 50) >&2
	echo >&2
}

line() {
	local len="$1"
	printf '%.0s-' $(seq "$len") >&2
	echo >&2
}
