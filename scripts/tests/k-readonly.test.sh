#!/usr/bin/env bash
# Checks that `k` opens the TUI read-only on a protected context (ZANVIL_KUBE_PROTECTED) and that
# `k --write` asks to retype the context name first. Fake k9s recording its arguments, real
# kubectl on a temporary kubeconfig (config subcommands only, no cluster).
# Usage: scripts/tests/k-readonly.test.sh
set -uo pipefail

ROOT="${ZANVIL_DIR:-$HOME/.zanvil}"

if ! command -v kubectl &>/dev/null; then
    echo "  skip kubectl not installed"
    exit 0
fi

TEST_TMPDIR=$(mktemp -d) || { echo "mktemp failed" >&2; exit 2; }
trap 'rm -rf "$TEST_TMPDIR"' EXIT
PASS=0 FAIL=0

check() {  # <label> <expected> <actual>
    if [[ "$3" == "$2" ]]; then
        printf '  ok   %s\n' "$1"; PASS=$((PASS + 1))
    else
        printf '  FAIL %s\n       expected: %s\n       got     : %s\n' "$1" "$2" "$3"; FAIL=$((FAIL + 1))
    fi
}

export HOME="$TEST_TMPDIR/home" TMPDIR="$TEST_TMPDIR/tmp/"
mkdir -p "$HOME/.kube" "$TMPDIR" "$TEST_TMPDIR/bin"
LOG="$TEST_TMPDIR/k9s.log"
printf '#!/bin/sh\necho "k9s $*" >> "%s"\n' "$LOG" > "$TEST_TMPDIR/bin/k9s"
chmod +x "$TEST_TMPDIR/bin/k9s"
export PATH="$TEST_TMPDIR/bin:$PATH" ZANVIL_KUBE_TUI=k9s
unset ZANVIL_KUBE_PROTECTED
cat > "$TEST_TMPDIR/shared.yml" <<'EOF'
apiVersion: v1
kind: Config
clusters:
- cluster: {server: "https://127.0.0.1:1"}
  name: c
users:
- name: u
  user: {token: fake}
contexts:
- context: {cluster: c, user: u}
  name: app-dev
- context: {cluster: c, user: u}
  name: app-prod
current-context: app-dev
EOF
export KUBECONFIG="$TEST_TMPDIR/shared.yml"
echo app-prod > "$TEST_TMPDIR/answer"

# Runs zsh code with the kube module loaded; the guard reads its answer from $2 (no TTY otherwise)
in_shell() {
    : > "$LOG"
    ZANVIL_DIR="$ROOT" ZANVIL_MODULE_KUBE=true _KUBE_GUARD_TTY="${2:-/nonexistent}" zsh -f -c "
        source \"$ROOT/core/ui.zsh\"; source \"$ROOT/modules/kube/kube_config.zsh\"
        source \"$ROOT/modules/kube/kube_guard.zsh\"
        $1" 2>/dev/null
    rc=$?
}

in_shell 'k app-prod web'
check "protected context: --readonly" "k9s --context app-prod --namespace web --readonly" "$(cat "$LOG")"
in_shell 'kube_switch app-prod >/dev/null; k'
check "per-shell protected context: --readonly" "k9s --readonly" "$(cat "$LOG")"
in_shell 'k --write app-prod'
check "k --write without a terminal: refused, k9s not run" "1:" "$rc:$(cat "$LOG")"
in_shell 'k --write app-prod' "$TEST_TMPDIR/answer"
check "k --write confirmed: write mode" "k9s --context app-prod --write" "$(cat "$LOG")"
in_shell 'k app-dev'
check "unprotected context: unchanged" "k9s --context app-dev" "$(cat "$LOG")"
in_shell 'k --write app-dev'
check "unprotected context: --write ignored" "k9s --context app-dev" "$(cat "$LOG")"

echo
echo "  $PASS ok, $FAIL failure(s)"
[[ $FAIL -eq 0 ]]
