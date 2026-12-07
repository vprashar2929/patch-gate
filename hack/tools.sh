#!/usr/bin/env bash
# Install the shellcheck and shfmt versions used by make lint.
# Binaries land in tmp/bin, which is not copied to a server.

set -eu -o pipefail

PROJECT_ROOT="$(git rev-parse --show-toplevel)"
LOCAL_BIN="$PROJECT_ROOT/tmp/bin"

declare -r PROJECT_ROOT LOCAL_BIN
declare -r SHFMT_VERSION="${SHFMT_VERSION:-v3.7.0}"
declare -r SHELLCHECK_VERSION="${SHELLCHECK_VERSION:-v0.10.0}"

# shellcheck source=utils.bash
source "$PROJECT_ROOT/hack/utils.bash"

host_os() {
	uname -s | tr '[:upper:]' '[:lower:]'
}

validate_version() {
	local cmd="$1"
	local version_arg="$2"
	local version_regex="$3"

	command -v "$cmd" >/dev/null 2>&1 || return 1
	[[ "$(eval "$cmd $version_arg" | grep -o "$version_regex")" =~ $version_regex ]] || return 1
	ok "$cmd matching $version_regex already installed"
}

version_shfmt() {
	shfmt --version
}

install_shfmt() {
	local os arch url

	validate_version shfmt --version "$SHFMT_VERSION" && return 0

	os="$(host_os)"
	case "$(uname -m)" in
	x86_64) arch="amd64" ;;
	arm64 | aarch64) arch="arm64" ;;
	*)
		fail "no shfmt build for $(uname -m)"
		return 1
		;;
	esac
	[[ "$os" == "darwin" || "$os" == "linux" ]] || {
		fail "no shfmt build for $os"
		return 1
	}

	info "installing shfmt $SHFMT_VERSION"
	url="https://github.com/mvdan/sh/releases/download/${SHFMT_VERSION}/shfmt_${SHFMT_VERSION}_${os}_${arch}"
	curl -fsSL -o "$LOCAL_BIN/shfmt" "$url" || {
		fail "failed to install shfmt"
		return 1
	}
	chmod +x "$LOCAL_BIN/shfmt"
	ok "shfmt $SHFMT_VERSION was installed successfully"
}

version_shellcheck() {
	shellcheck --version
}

install_shellcheck() {
	local os arch url tmp

	validate_version shellcheck --version "version: ${SHELLCHECK_VERSION#v}" && return 0

	os="$(host_os)"
	case "$(uname -m)" in
	x86_64) arch="x86_64" ;;
	arm64 | aarch64) arch="aarch64" ;;
	*)
		fail "no shellcheck build for $(uname -m)"
		return 1
		;;
	esac
	[[ "$os" == "darwin" || "$os" == "linux" ]] || {
		fail "no shellcheck build for $os"
		return 1
	}

	info "installing shellcheck $SHELLCHECK_VERSION"
	url="https://github.com/koalaman/shellcheck/releases/download/${SHELLCHECK_VERSION}/shellcheck-${SHELLCHECK_VERSION}.${os}.${arch}.tar.xz"
	tmp="$(mktemp -d)"
	curl -fsSL "$url" | tar -xJf - -C "$tmp" || {
		rm -rf "$tmp"
		fail "failed to install shellcheck"
		return 1
	}
	mv "$tmp/shellcheck-${SHELLCHECK_VERSION}/shellcheck" "$LOCAL_BIN/shellcheck"
	chmod +x "$LOCAL_BIN/shellcheck"
	rm -rf "$tmp"
	ok "shellcheck $SHELLCHECK_VERSION was installed successfully"
}

install_all() {
	local tool ret=0

	info "installing all tools ..."
	for tool in $(declare -F | cut -f3 -d ' ' | grep install_ | grep -v install_all); do
		"$tool" || ret=1
	done
	return "$ret"
}

version_all() {
	local version_tool tool location

	header "Versions"
	for version_tool in $(declare -F | cut -f3 -d ' ' | grep version_ | grep -v version_all); do
		tool="${version_tool#version_}"
		location="$(command -v "$tool")"
		info "$tool -> $location"
		"$version_tool"
		echo
	done
	line 50
}

main() {
	local op="${1:-all}"
	shift || true

	mkdir -p "$LOCAL_BIN"
	export PATH="$LOCAL_BIN:$PATH"

	if [[ "$op" == "version" ]]; then
		version_all
		return $?
	fi

	install_"$op"
	version_"$op"
}

main "$@"
