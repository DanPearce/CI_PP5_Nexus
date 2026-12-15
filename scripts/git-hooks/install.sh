#!/usr/bin/env bash
# Install or remove the gitleaks pre-push hook (idempotent, chains existing hooks).
set -euo pipefail

MANAGED_MARKER='gitleaks-pre-push-managed'
CHAIN_NAME='pre-push.gitleaks-chain'
BODY_NAME='gitleaks-pre-push-body.sh'
CURSOR_SYMLINK_MARKER='.gitleaks-cursor-pre-push-symlink'

usage() {
	cat <<'EOF'
Usage: scripts/git-hooks/install.sh [--uninstall]

Installs the gitleaks pre-push hook into the repository's effective hooks directory
(git rev-parse --git-path hooks). Copies a self-contained scanner into that directory.
Safe to run twice. Chains an existing pre-push hook without removing it.

When core.hooksPath points at a Cursor-managed dispatcher directory, the scanner installs
into the repository's original .git/hooks path (read by the dispatcher) and a pre-push
symlink to .dispatcher is added only if missing.

  --uninstall  Restore the pre-install pre-push hook and remove gitleaks files.
EOF
}

repo_root="$(git rev-parse --show-toplevel)"
src_hook="$repo_root/scripts/git-hooks/pre-push"
git_common="$(git rev-parse --git-common-dir)"
if [[ "$git_common" != /* ]]; then
	git_common="$repo_root/$git_common"
fi
default_git_hooks="$(cd "$git_common/hooks" && pwd)"

effective_hooks_rel="$(git rev-parse --git-path hooks)"
if [[ "$effective_hooks_rel" = /* ]]; then
	effective_hooks_dir="$effective_hooks_rel"
else
	effective_hooks_dir="$repo_root/$effective_hooks_rel"
fi
effective_hooks_dir="$(cd "$effective_hooks_dir" && pwd)"

mode=install
if [ "${1:-}" = '--uninstall' ]; then
	mode=uninstall
elif [ -n "${1:-}" ]; then
	usage >&2
	exit 2
fi

if [ ! -f "$src_hook" ]; then
	echo "install.sh: missing $src_hook" >&2
	exit 1
fi

is_cursor_dispatcher_dir() {
	[ -f "$1/.dispatcher" ] && grep -q '@cursor-managed' "$1/.dispatcher" 2>/dev/null
}

resolve_install_hooks_dir() {
	# Prints the directory where gitleaks pre-push body/wrapper/chain files live.
	local install_dir="$effective_hooks_dir"
	if is_cursor_dispatcher_dir "$effective_hooks_dir"; then
		local original_path_file="$effective_hooks_dir/.cursor-original-hooks-path"
		if [ -f "$original_path_file" ]; then
			local original_path
			original_path="$(tr -d '\n' <"$original_path_file")"
			if [[ "$original_path" = /* ]]; then
				install_dir="$original_path"
			else
				install_dir="$repo_root/$original_path"
			fi
		else
			install_dir="$default_git_hooks"
		fi
		install_dir="$(cd "$install_dir" && pwd)"
	fi
	printf '%s' "$install_dir"
}

hooks_dir="$(resolve_install_hooks_dir)"
target="$hooks_dir/pre-push"
chain="$hooks_dir/$CHAIN_NAME"
body="$hooks_dir/$BODY_NAME"
cursor_symlink_marker="$hooks_dir/$CURSOR_SYMLINK_MARKER"
cursor_pre_push="$effective_hooks_dir/pre-push"

warn_tooling() {
	if [ -d "$repo_root/.husky" ]; then
		echo "install.sh: .husky/ present — verify Husky and this hook both run on push." >&2
	fi
	if [ -f "$repo_root/.pre-commit-config.yaml" ]; then
		echo "install.sh: .pre-commit-config.yaml present — pre-commit may manage hooks separately." >&2
	fi
	local local_hp global_hp
	local_hp="$(git config --local --get core.hooksPath || true)"
	global_hp="$(git config --global --get core.hooksPath || true)"
	if [ -n "$local_hp" ] || [ -n "$global_hp" ]; then
		if is_cursor_dispatcher_dir "$effective_hooks_dir"; then
			echo "install.sh: Cursor core.hooksPath detected — gitleaks installs to $hooks_dir; pre-push dispatches via $effective_hooks_dir." >&2
		else
			echo "install.sh: core.hooksPath is set; installing to effective hooks dir: $hooks_dir" >&2
		fi
	fi
}

is_managed() {
	[ -f "$1" ] && grep -q "$MANAGED_MARKER" "$1" 2>/dev/null
}

write_wrapper() {
	tmp="$(mktemp)"
	# Literal script text for the installed wrapper; nothing here should expand.
	# shellcheck disable=SC2016
	{
		echo '#!/usr/bin/env sh'
		echo "# $MANAGED_MARKER"
		echo 'set -eu'
		echo '_hook_dir="$(CDPATH= cd -- "$(dirname "$0")" && pwd)"'
		echo "_stdin=\$(mktemp \"\${TMPDIR:-/tmp}/gitleaks-pre-push-stdin.XXXXXX\")"
		echo 'trap "rm -f \"$_stdin\"" EXIT'
		echo 'cat >"$_stdin"'
		echo '"$_hook_dir/gitleaks-pre-push-body.sh" "$@" <"$_stdin" || exit $?'
		echo 'if [ -x "$_hook_dir/pre-push.gitleaks-chain" ]; then'
		echo '	"$_hook_dir/pre-push.gitleaks-chain" "$@" <"$_stdin" || exit $?'
		echo 'fi'
	} >"$tmp"
	chmod +x "$tmp"
	mv "$tmp" "$target"
}

ensure_cursor_pre_push_dispatcher() {
	if ! is_cursor_dispatcher_dir "$effective_hooks_dir"; then
		return 0
	fi
	if [ -L "$cursor_pre_push" ] && [ "$(readlink "$cursor_pre_push")" = ".dispatcher" ]; then
		return 0
	fi
	if [ -e "$cursor_pre_push" ]; then
		echo "install.sh: refusing to replace non-dispatcher pre-push at $cursor_pre_push" >&2
		echo "install.sh: remove or rename it, then re-run install." >&2
		exit 1
	fi
	ln -s .dispatcher "$cursor_pre_push"
	touch "$cursor_symlink_marker"
}

remove_cursor_pre_push_dispatcher() {
	if [ -f "$cursor_symlink_marker" ] && [ -L "$cursor_pre_push" ] && [ "$(readlink "$cursor_pre_push")" = ".dispatcher" ]; then
		rm -f "$cursor_pre_push" "$cursor_symlink_marker"
	fi
}

if [ "$mode" = uninstall ]; then
	remove_cursor_pre_push_dispatcher
	if is_managed "$target"; then
		rm -f "$target" "$body" "$cursor_symlink_marker"
		if [ -f "$chain" ]; then
			mv "$chain" "$target"
			chmod +x "$target"
			echo "Restored previous pre-push hook."
		else
			echo "Removed gitleaks pre-push hook."
		fi
		exit 0
	fi
	echo "No managed gitleaks pre-push hook found in $hooks_dir" >&2
	exit 1
fi

warn_tooling
mkdir -p "$hooks_dir"
ensure_cursor_pre_push_dispatcher

if is_managed "$target"; then
	cp "$src_hook" "$body"
	chmod +x "$body"
	write_wrapper
	echo "Refreshed gitleaks pre-push hook in $target"
	exit 0
fi

if [ -f "$target" ] && [ ! -f "$chain" ]; then
	cp -p "$target" "$chain"
	chmod +x "$chain"
	echo "Chained existing pre-push to $CHAIN_NAME"
fi

cp "$src_hook" "$body"
chmod +x "$body"
write_wrapper
echo "Installed pre-push hook to $target"