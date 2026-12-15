#!/usr/bin/env bash
# Integration tests for scripts/git-hooks/pre-push + install.sh (throwaway repos only).
# shellcheck disable=SC2030,SC2031  # PATH is exported inside a command subshell on purpose
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK_SRC="$ROOT/scripts/git-hooks/pre-push"
INSTALL="$ROOT/scripts/git-hooks/install.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/gitleaks-hook-test.XXXXXX")"
SPACE_WORK="${WORK}/repo dir"
ZERO_OID='0000000000000000000000000000000000000000'
PASS=0
FAIL=0

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
git config --global user.email 'hook-test@example.test'
git config --global user.name 'hook-test'
git config --global init.defaultBranch main

log() { echo "== $*"; }
pass() { PASS=$((PASS + 1)); echo "PASS $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL $1"; }

assert_exit() {
	local name want
	name=$1
	want=$2
	shift 2
	set +e
	"$@" >/dev/null 2>&1
	got=$?
	set -e
	if [ "$got" -eq "$want" ]; then pass "$name"; else fail "$name (wanted exit $want, got $got)"; fi
}

assert_secret_block() {
	local name out got
	name=$1
	shift
	set +e
	out=$("$@" 2>&1)
	got=$?
	set -e
	if [ "$got" -ne 1 ]; then
		fail "$name (wanted exit 1, got $got)"
		return
	fi
	if grep -q 'commit scan mismatch' <<<"$out"; then
		fail "$name (commit scan mismatch)"
		return
	fi
	if grep -q 'blocked push' <<<"$out"; then
		pass "$name"
	else
		fail "$name (expected a secret finding)"
	fi
}

run_push() {
	local remote=$1 hooks
	shift
	hooks="$(git -C "$SPACE_WORK" rev-parse --git-path hooks)"
	if [[ "$hooks" != /* ]]; then
		hooks="$SPACE_WORK/$hooks"
	fi
	( cd "$SPACE_WORK" && printf '%s\n' "$@" | "$hooks/pre-push" "$remote" 'git@example.test:fake.git' )
}

setup_repo() {
	mkdir -p "$SPACE_WORK"
	git -C "$SPACE_WORK" init -q
	git -C "$SPACE_WORK" config user.email 'hook-test@example.test'
	git -C "$SPACE_WORK" config user.name 'hook-test'
	git -C "$SPACE_WORK" init -q --bare "$WORK/remote.git"
	git -C "$SPACE_WORK" remote add origin "$WORK/remote.git"
	mkdir -p "$SPACE_WORK/scripts/git-hooks"
	cp "$INSTALL" "$SPACE_WORK/scripts/git-hooks/install.sh"
	cp "$HOOK_SRC" "$SPACE_WORK/scripts/git-hooks/pre-push"
	chmod +x "$SPACE_WORK/scripts/git-hooks/"*.sh
}

install_hook() {
	git -C "$SPACE_WORK" config --local --unset core.hooksPath 2>/dev/null || true
	( cd "$SPACE_WORK" && bash scripts/git-hooks/install.sh )
}

REAL_GIT="$(command -v git)"
write_git_shim() {
	mkdir -p "$WORK/gitbin"
	cat >"$WORK/gitbin/git" <<SHIM
#!/bin/sh
if [ "\$1" = "rev-list" ] && [ -n "\${GIT_SHIM_FAIL_REV_LIST:-}" ]; then
	echo "shim: rev-list blocked" >&2
	exit 1
fi
if [ "\$1" = "diff-tree" ] && [ -n "\${GIT_SHIM_FAIL_DIFF_TREE:-}" ]; then
	echo "shim: diff-tree blocked" >&2
	exit 1
fi
exec "$REAL_GIT" "\$@"
SHIM
	chmod +x "$WORK/gitbin/git"
}

run_push_git_shim() {
	local shim_var=$1 remote=$2
	shift 2
	write_git_shim
	local hooks hook_body
	hooks="$(git -C "$SPACE_WORK" rev-parse --git-path hooks)"
	if [[ "$hooks" != /* ]]; then hooks="$SPACE_WORK/$hooks"; fi
	hook_body="$hooks/gitleaks-pre-push-body.sh"
	[ -f "$hook_body" ] || hook_body="$hooks/pre-push"
	(
		cd "$SPACE_WORK" || exit 1
		export PATH="$WORK/gitbin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
		if [ "$shim_var" = GIT_SHIM_FAIL_REV_LIST ]; then export GIT_SHIM_FAIL_REV_LIST=1; else export GIT_SHIM_FAIL_DIFF_TREE=1; fi
		printf '%s\n' "$@" | "$hook_body" "$remote" 'git@example.test:fake.git'
	)
}

log "setup"
setup_repo
install_hook

log "clean push"
echo safe >"$SPACE_WORK/f"
git -C "$SPACE_WORK" add f
git -C "$SPACE_WORK" commit -qm clean
H1=$(git -C "$SPACE_WORK" rev-parse HEAD)
git -C "$SPACE_WORK" push -q origin main
echo more >>"$SPACE_WORK/f"
git -C "$SPACE_WORK" commit -qam two
H2=$(git -C "$SPACE_WORK" rev-parse HEAD)
assert_exit "clean push allowed" 0 run_push origin "refs/heads/main $H2 refs/heads/main $H1"

log "deletion-only commit (gitleaks scans nothing for it)"
git -C "$SPACE_WORK" checkout -q main
echo keep >"$SPACE_WORK/keep"
git -C "$SPACE_WORK" add keep
git -C "$SPACE_WORK" commit -qm add-keep
HK=$(git -C "$SPACE_WORK" rev-parse HEAD)
git -C "$SPACE_WORK" rm -q keep
git -C "$SPACE_WORK" commit -qm remove-keep
HD=$(git -C "$SPACE_WORK" rev-parse HEAD)
assert_exit "deletion-only commit push allowed" 0 run_push origin "refs/heads/main $HD refs/heads/main $HK"

log "binary-only commit (gitleaks scans nothing for it)"
git -C "$SPACE_WORK" checkout -q main
HP_BASE=$(git -C "$SPACE_WORK" rev-parse HEAD)
git -C "$SPACE_WORK" checkout -qb binonly
printf '\211PNG\r\n\032\n\0\0\0\rIHDR' >"$SPACE_WORK/pic.png"
git -C "$SPACE_WORK" add pic.png
git -C "$SPACE_WORK" commit -qm png-only
HP=$(git -C "$SPACE_WORK" rev-parse HEAD)
assert_exit "binary-only commit push allowed" 0 run_push origin "refs/heads/binonly $HP refs/heads/binonly $HP_BASE"
git -C "$SPACE_WORK" checkout -q main

log "mixed binary and text is still scanned"
git -C "$SPACE_WORK" checkout -q main
HMIX_BASE=$(git -C "$SPACE_WORK" rev-parse HEAD)
git -C "$SPACE_WORK" checkout -qb mixedsec
printf '\211PNG\r\n\032\n\0\0\0\rIHDR' >"$SPACE_WORK/other.png"
MIX_TOK="ghp_$(openssl rand -hex 20)"
printf '%s\n' "$MIX_TOK" >"$SPACE_WORK/note.txt"
git -C "$SPACE_WORK" add other.png note.txt
git -C "$SPACE_WORK" commit -qm mixed-secret
HMIX=$(git -C "$SPACE_WORK" rev-parse HEAD)
assert_secret_block "mixed binary and text secret blocked" run_push origin "refs/heads/mixedsec $HMIX refs/heads/mixedsec $HMIX_BASE"
unset MIX_TOK
git -C "$SPACE_WORK" checkout -q main

log "empty commit (still not counted)"
git -C "$SPACE_WORK" checkout -qb emptybr
git -C "$SPACE_WORK" commit -q --allow-empty -m empty
HE=$(git -C "$SPACE_WORK" rev-parse HEAD)
HE_BASE=$(git -C "$SPACE_WORK" rev-parse HEAD^)
assert_exit "empty commit push allowed" 0 run_push origin "refs/heads/emptybr $HE refs/heads/emptybr $HE_BASE"
git -C "$SPACE_WORK" checkout -q main

log "merge commit (still not counted)"
git -C "$SPACE_WORK" checkout -qb mergebase
echo merge-base >"$SPACE_WORK/merge-base.txt"
git -C "$SPACE_WORK" add merge-base.txt
git -C "$SPACE_WORK" commit -qm merge-base
MB=$(git -C "$SPACE_WORK" rev-parse HEAD)
git -C "$SPACE_WORK" checkout -qb mergeside
echo merge-side >"$SPACE_WORK/merge-side.txt"
git -C "$SPACE_WORK" add merge-side.txt
git -C "$SPACE_WORK" commit -qm merge-side
git -C "$SPACE_WORK" checkout -q mergebase
git -C "$SPACE_WORK" merge -q --no-ff mergeside -m merge
MM=$(git -C "$SPACE_WORK" rev-parse HEAD)
assert_exit "merge commit push allowed" 0 run_push origin "refs/heads/mergebase $MM refs/heads/mergebase $MB"
git -C "$SPACE_WORK" checkout -q main

log "gitleaks missing blocked"
assert_exit "missing gitleaks" 1 env GITLEAKS_PRE_PUSH_ONLY_PATH=1 PATH=/usr/bin:/bin:/sbin "$HOOK_SRC" origin <<<"refs/heads/main $H2 refs/heads/main $H1"

log "new branch"
git -C "$SPACE_WORK" checkout -q main
git -C "$SPACE_WORK" checkout -qb newb
echo nb >"$SPACE_WORK/n"
git -C "$SPACE_WORK" add n
git -C "$SPACE_WORK" commit -qm newb
HN=$(git -C "$SPACE_WORK" rev-parse HEAD)
assert_exit "new branch push" 0 run_push origin "refs/heads/newb $HN refs/heads/newb $ZERO_OID"

log "deletion allowed"
assert_exit "branch deletion" 0 run_push origin "refs/heads/old $ZERO_OID refs/heads/old $H1"

log "several refs in one push"
git -C "$SPACE_WORK" checkout main
echo a >>"$SPACE_WORK/f"
git -C "$SPACE_WORK" commit -qam multi
HM=$(git -C "$SPACE_WORK" rev-parse HEAD)
git -C "$SPACE_WORK" checkout newb
echo b >>"$SPACE_WORK/n"
git -C "$SPACE_WORK" commit -qam multi2
HN2=$(git -C "$SPACE_WORK" rev-parse HEAD)
assert_exit "multiple refs" 0 run_push origin \
	"refs/heads/main $HM refs/heads/main $H2" \
	"refs/heads/newb $HN2 refs/heads/newb $HN"

log "tag push"
TC=$(git -C "$SPACE_WORK" rev-parse HEAD)
git -C "$SPACE_WORK" tag -a vtest -m t "$TC"
TG=$(git -C "$SPACE_WORK" rev-parse vtest^{})
assert_exit "tag push" 0 run_push origin "refs/tags/vtest $TG refs/tags/vtest $ZERO_OID"

log "force update (fall back to not --remotes)"
git -C "$SPACE_WORK" checkout main
git -C "$SPACE_WORK" reset -q --hard "$H1"
echo force >>"$SPACE_WORK/f"
git -C "$SPACE_WORK" commit -qam force
HF=$(git -C "$SPACE_WORK" rev-parse HEAD)
assert_exit "force push range" 0 run_push origin "refs/heads/main $HF refs/heads/main $H2"

log "git rev-list failure blocked"
assert_exit "rev-list failure" 1 run_push_git_shim GIT_SHIM_FAIL_REV_LIST origin "refs/heads/main $HF refs/heads/main $H1"

log "git diff-tree failure blocked"
assert_exit "diff-tree failure" 1 run_push_git_shim GIT_SHIM_FAIL_DIFF_TREE origin "refs/heads/main $HF refs/heads/main $H1"

log "scanner ERR log blocked (exit 0)"
mkdir -p "$WORK/errbin"
printf '%s\n' '#!/bin/sh' 'echo "2:00PM ERR simulated scanner failure" >&2' 'echo "2:00PM INF 1 commits scanned."' 'exit 0' >"$WORK/errbin/gitleaks"
chmod +x "$WORK/errbin/gitleaks"
PATH_SAVE="$PATH"
PATH="$WORK/errbin:/usr/bin:/bin:/usr/sbin:/sbin"
assert_exit "scanner ERR logged" 1 run_push origin "refs/heads/main $HF refs/heads/main $H1"

log "scanner zero commits scanned blocked (exit 0)"
printf '%s\n' '#!/bin/sh' 'echo "2:00PM INF 0 commits scanned."' 'exit 0' >"$WORK/errbin/gitleaks"
chmod +x "$WORK/errbin/gitleaks"
assert_exit "scanner zero scanned mismatch" 1 run_push origin "refs/heads/main $HF refs/heads/main $H1"
PATH="$PATH_SAVE"

log "secret blocked"
git -C "$SPACE_WORK" checkout -qb leak
TOK="ghp_$(openssl rand -hex 20)"
printf '%s\n' "$TOK" >"$SPACE_WORK/tok.txt"
git -C "$SPACE_WORK" add tok.txt
git -C "$SPACE_WORK" commit -qm leak
HL=$(git -C "$SPACE_WORK" rev-parse HEAD)
assert_secret_block "secret push blocked" run_push origin "refs/heads/leak $HL refs/heads/leak $ZERO_OID"

log "existing hook chained"
hooks="$(git -C "$SPACE_WORK" rev-parse --git-path hooks)"
if [[ "$hooks" != /* ]]; then hooks="$SPACE_WORK/$hooks"; fi
printf '%s\n' '#!/bin/sh' 'exit 1' >"$hooks/pre-push.gitleaks-chain"
chmod +x "$hooks/pre-push.gitleaks-chain"
assert_exit "chained hook failure blocks" 1 run_push origin "refs/heads/main $HF refs/heads/main $H1"
printf '%s\n' '#!/bin/sh' 'exit 0' >"$hooks/pre-push.gitleaks-chain"
chmod +x "$hooks/pre-push.gitleaks-chain"

log "install twice idempotent"
install_hook >/dev/null 2>&1
install_hook >/dev/null 2>&1
managed=$(grep -c 'gitleaks-pre-push-managed' "$hooks/pre-push" || true)
if [ -f "$hooks/gitleaks-pre-push-body.sh" ]; then body_count=1; else body_count=0; fi
if [ "$managed" -ge 1 ] && [ "$body_count" -eq 1 ]; then pass "idempotent install"; else fail "idempotent install"; fi

log "core.hooksPath (Cursor dispatcher layout)"
CURSOR_HOOKS="$WORK/cursor hooks"
mkdir -p "$CURSOR_HOOKS" "$SPACE_WORK/.git/hooks"
cp "$WORK/errbin/gitleaks" "$SPACE_WORK/.git/hooks/placeholder" 2>/dev/null || true
cat >"$CURSOR_HOOKS/.dispatcher" <<'DISPATCH'
#!/bin/bash
# @cursor-managed
set -e
HOOKS_DIR="$(cd "$(dirname "$0")" && pwd)"
HOOK_STDIN="$(cat)"
ORIGINAL="$(cat "$HOOKS_DIR/.cursor-original-hooks-path")"
if [ -x "$ORIGINAL/pre-push" ]; then
	printf '%s\n' "$HOOK_STDIN" | "$ORIGINAL/pre-push" "$@"
fi
DISPATCH
chmod +x "$CURSOR_HOOKS/.dispatcher"
printf '%s\n' "$SPACE_WORK/.git/hooks" >"$CURSOR_HOOKS/.cursor-original-hooks-path"
git -C "$SPACE_WORK" config core.hooksPath "$CURSOR_HOOKS"
( cd "$SPACE_WORK" && bash scripts/git-hooks/install.sh ) >/dev/null 2>&1
if [ -L "$CURSOR_HOOKS/pre-push" ] && [ "$(readlink "$CURSOR_HOOKS/pre-push")" = ".dispatcher" ]; then
	pass "cursor pre-push dispatcher symlink"
else
	fail "cursor pre-push dispatcher symlink"
fi
if [ -f "$SPACE_WORK/.git/hooks/gitleaks-pre-push-body.sh" ]; then
	pass "cursor install targets original hooks path"
else
	fail "cursor install targets original hooks path"
fi
PATH_SAVE="$PATH"
PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
assert_exit "cursor hooksPath push allowed" 0 run_push origin "refs/heads/main $HF refs/heads/main $H1"
PATH="$PATH_SAVE"
( cd "$SPACE_WORK" && bash scripts/git-hooks/install.sh --uninstall ) >/dev/null
if [ ! -e "$CURSOR_HOOKS/pre-push" ]; then pass "cursor symlink removed on uninstall"; else fail "cursor symlink removed on uninstall"; fi

log "uninstall restores original (default hooks path)"
git -C "$SPACE_WORK" config --local --unset core.hooksPath
install_hook >/dev/null 2>&1
hooks="$(git -C "$SPACE_WORK" rev-parse --git-path hooks)"
if [[ "$hooks" != /* ]]; then hooks="$SPACE_WORK/$hooks"; fi
printf '%s\n' '#!/bin/sh' 'echo chained-ok' 'exit 0' >"$hooks/pre-push.gitleaks-chain"
chmod +x "$hooks/pre-push.gitleaks-chain"
ORIG=$(cat "$hooks/pre-push.gitleaks-chain")
( cd "$SPACE_WORK" && bash scripts/git-hooks/install.sh --uninstall ) >/dev/null
REST=$(cat "$hooks/pre-push")
if [ "$ORIG" = "$REST" ]; then pass "uninstall restore"; else fail "uninstall restore"; fi

echo "----"
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]