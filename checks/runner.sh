#!/usr/bin/env bash
# GitLab Runner. gitlab-runner is a single binary. Docker is the executor.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	root="$(cd "$(dirname "$0")/.." && pwd)"
	phase="${1:-}"
	shift || true
	exec "$root/va-check.sh" ${phase:+"$phase"} --role runner "$@"
fi

runner_matches() {
	unit_loaded gitlab-runner.service
}

runner_collect() {
	local bin
	if unit_active gitlab-runner.service; then
		note_pass "gitlab-runner.service is active"
	else
		note_block "gitlab-runner.service is not active"
	fi
	bin="$(command -v gitlab-runner || true)"
	[[ -n "$bin" ]] || bin="/usr/bin/gitlab-runner"
	if sudo "$bin" verify >"$ARTIFACT_DIR/runner-verify.txt" 2>&1; then
		note_pass "gitlab-runner verify succeeded"
	else
		note_block "gitlab-runner verify failed"
	fi
	if unit_active docker.service; then
		note_pass "docker.service is active"
	else
		note_block "docker.service is not active"
	fi
	docker_ps >"$ARTIFACT_DIR/runner-docker.txt" 2>"$ARTIFACT_DIR/runner-docker.err" ||
		note_review "docker ps failed on the runner"
}

runner_pre() { runner_collect; }
runner_post() { runner_collect; }
