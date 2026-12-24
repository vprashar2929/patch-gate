#!/usr/bin/env bash
# Sourced only for upgrade-containerd. The caller runs as the operator.
# sudo is NOEXEC, so tar runs unprivileged and each service/file operation
# runs separately. Only the three pinned executables cross into /usr/local/bin.

containerd_block() {
	note_block "$*"
	exit 2
}

containerd_check_host() {
	local host file owner status pid
	host="$(hostname -s)"
	[[ "$host" == "${TARGET_NODE%%.*}" ]] ||
		containerd_block "local host $host does not match drained node $TARGET_NODE"
	[[ "$(uname -sm)" == "Linux x86_64" ]] || containerd_block "this release requires Linux x86_64"
	k8s_matches || containerd_block "kubelet.service is not installed"
	[[ "$(unit_exec_path containerd)" == "$bin/containerd" ]] ||
		containerd_block "containerd.service must run $bin/containerd"
	[[ "$(systemctl show containerd -p KillMode --value)" == process ]] ||
		containerd_block "expected KillMode=process to preserve running shims"
	sudo_ensure || containerd_block "sudo authentication failed"
	pid="$(systemctl show containerd -p MainPID --value)"
	[[ "$pid" =~ ^[1-9][0-9]*$ && "$(sudo readlink "/proc/$pid/exe")" == "$bin/containerd" ]] ||
		containerd_block "the running containerd executable differs from $bin/containerd"
	if sudo /usr/bin/test -r /etc/kubernetes/admin.conf; then
		k8s_resolve_node "$TARGET_NODE" || exit 2
		[[ "$(k8s_unschedulable "$K8S_NODE")" == true ]] ||
			containerd_block "could not verify that $K8S_NODE is cordoned"
	fi
	note_pass "operator confirmed drain and workload recovery for $TARGET_NODE"
	for file in "${files[@]}"; do
		[[ -f "$bin/$file" && -x "$bin/$file" && ! -L "$bin/$file" ]] ||
			containerd_block "expected a regular executable at $bin/$file"
		status=0
		owner="$(LC_ALL=C rpm -qf "$bin/$file" 2>&1)" || status=$?
		[[ "$status" == 1 && "$owner" == "file $bin/$file is not owned by any package" ]] ||
			containerd_block "cannot confirm standalone binary $file: $owner"
	done
}

# Verify the privileged copies, even if the input archive or extraction
# directory was changed after the initial checksum. Digests from the upstream
# containerd v2.0.12 linux-amd64 release.
containerd_verify_files() {
	local dir="$1"
	sudo sha256sum -c - <<EOF
f8fad72565f7c2d2083c172a919486b24dff8143b5f366b5c62e822eed0d4888  $dir/containerd
767523a637fc69c89ed35a8fd9f076761e42ff63adc48d02cce0e5fbb81170c1  $dir/containerd-shim-runc-v2
37525d2ce0c6c85f3acbef40c2826b70a7afab6b9c91fe3da53b0b265879687b  $dir/ctr
EOF
}

containerd_backup() {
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

containerd_stage() {
	local archive="$1" digest
	digest=d30b9ac38287bf581a79bd8ab874e385047fb7583d2d7357ceeb4d2492842ca9
	[[ -f "$archive" && -r "$archive" ]] || containerd_block "cannot read archive $archive"
	[[ "$(sha256sum <"$archive")" == "$digest  -" ]] ||
		containerd_block "archive SHA-256 differs from containerd $target linux-amd64"
	write_artifact containerd-archive.sha256 "$digest"
	tar -xzf "$archive" -C "$unpack" bin/containerd bin/containerd-shim-runc-v2 bin/ctr
	stage="$(sudo mktemp -d "$bin/.containerd-stage-XXXXXXXX")"
	sudo install -o root -g root -m 0755 "$unpack/bin/"{containerd,containerd-shim-runc-v2,ctr} "$stage/"
	containerd_verify_files "$stage" >"$ARTIFACT_DIR/containerd-staged.sha256" ||
		containerd_block "staged binaries failed verification. See containerd-staged.sha256"
	sudo "$stage/containerd" --version >"$ARTIFACT_DIR/containerd-staged-version.txt"
	sudo restorecon -n "$bin/containerd"
	note_pass "verified the archive and all three staged containerd $target binaries"
}

# Verify the live runtime independently of writing the evidence files.
containerd_runtime_ready() {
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
	cri_info="$(sudo "$bin/crictl" --runtime-endpoint "unix://$socket" info)" || return 1
	k8s_crictl_state - <<<"$cri_info"
}

containerd_save_evidence() {
	write_artifact "$1-ctr.txt" "$ctr_version"
	write_artifact "$1-crictl.txt" "$cri_version"
	write_artifact "$1-info.txt" "$cri_info"
}

containerd_stop() {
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
containerd_start() {
	local expected="$1" attempt
	sudo systemctl start containerd || return 1
	sudo systemctl start kubelet || return 1
	for attempt in {1..10}; do
		containerd_runtime_ready "$expected" && return 0
		[[ "$attempt" == 10 ]] || sleep 2
	done
	return 1
}

containerd_rollback() {
	local file failed=0
	info "Restoring containerd $previous. Keep this node cordoned."
	if [[ "$recovery" == restore ]]; then
		containerd_stop || return 1
		for file in "${files[@]}"; do
			sudo mv -fT "$stage/$file.old" "$bin/$file" || failed=1
		done
		[[ "$failed" == 0 ]] || return 1
	fi
	containerd_start "$previous"
}

containerd_finish() {
	local rc="$1" file
	trap - EXIT
	trap '' HUP INT TERM
	set +e
	if [[ "$rc" != 0 && "$CHECK_BLOCK" == 0 ]]; then
		note_block "$step failed or was interrupted"
	fi
	if [[ -n "$recovery" ]]; then
		if containerd_rollback; then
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
	target=2.0.12
	backup="" stage="" unpack=""
	recovery=""
	step="containerd preflight"
	trap 'containerd_finish "$?"' EXIT
	trap 'exit 2' HUP INT TERM

	# A directory lock survives atomic renames and covers other login users.
	exec 9<"$bin"
	flock -n 9 || containerd_block "cannot acquire the containerd upgrade lock on $bin"
	containerd_check_host
	k8s_version "$bin/containerd" "$ARTIFACT_DIR/containerd-before.txt"
	previous="$(awk 'NR==1 {sub(/^v/, "", $3); print $3}' "$ARTIFACT_DIR/containerd-before.txt")"
	if [[ ! "$previous" =~ ^2\.0\.(0|[1-9][0-9]*)$ ]] || ((${previous##*.} > ${target##*.})); then
		containerd_block "expected containerd 2.0.x at or below $target, found $previous"
	fi
	containerd_runtime_ready "$previous" ||
		containerd_block "services, ctr server, CRI version or runtime/network health did not match containerd $previous"
	containerd_save_evidence before
	if [[ "$previous" == "$target" ]]; then
		containerd_verify_files "$bin" >"$ARTIFACT_DIR/containerd-installed.sha256" ||
			containerd_block "reported version is $target but installed binaries failed verification. See containerd-installed.sha256"
		note_pass "containerd $target already installed and healthy. Services left running."
		exit 0
	fi
	info "Upgrading local containerd $previous to $target"
	unpack="$(mktemp -d "$HOME/.containerd-unpack-XXXXXXXX")"
	step="containerd staging and checksum verification"
	containerd_stage "${1:-$HOME/containerd-$target-linux-amd64.tar.gz}"
	step="containerd backup"
	containerd_backup

	step="stopping kubelet and containerd"
	recovery=restart
	containerd_stop
	step="containerd binary replacement"
	recovery=restore
	for file in "${files[@]}"; do
		sudo mv -fT "$stage/$file" "$bin/$file"
		sudo restorecon "$bin/$file"
	done
	containerd_verify_files "$bin"
	step="starting services and verifying containerd $target"
	containerd_start "$target"
	recovery=""
	step="saving evidence for the healthy containerd $target runtime"
	k8s_version "$bin/containerd" "$ARTIFACT_DIR/containerd-version.txt"
	containerd_save_evidence after
	note_pass "containerd $target installed and running, kubelet active, runtime and network ready"
)
