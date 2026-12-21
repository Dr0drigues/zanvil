#!/usr/bin/env bash
# Checks that zanvil-docker-clean removes exactly the volumes its dry-run shows: listed before
# any prune (pruning containers orphans more volumes), anonymous only (named volumes hold data).
# Stateful fake docker on PATH, the real daemon is never reached.
# Usage: scripts/tests/docker-clean.test.sh
set -uo pipefail

ROOT="${ZANVIL_DIR:-$HOME/.zanvil}"

TEST_TMPDIR=$(mktemp -d) || { echo "mktemp failed" >&2; exit 2; }
trap 'rm -rf "$TEST_TMPDIR"' EXIT
pass=0
fail=0

check() {
    local label="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        printf '  ok   %s\n' "$label"; pass=$((pass + 1))
    else
        printf '  FAIL %s\n       expected: %s\n       actual  : %s\n' "$label" "$expected" "$actual"
        fail=$((fail + 1))
    fi
}

BIN="$TEST_TMPDIR/bin"
LOG="$TEST_TMPDIR/docker.log"
mkdir -p "$BIN"
ANON1=$(printf 'a%.0s' {1..64})
ANON2=$(printf 'b%.0s' {1..64})
# One stopped container whose anonymous volume ANON2 becomes dangling once containers are pruned
cat > "$BIN/docker" <<EOS
#!/usr/bin/env bash
echo "docker \$*" >> "$LOG"
case "\$*" in
    "ps -a -q"*) [[ -f "$TEST_TMPDIR/pruned" ]] || echo c1 ;;
    "container prune"*) touch "$TEST_TMPDIR/pruned" ;;
    "volume ls"*) echo $ANON1; echo pgdata; [[ -f "$TEST_TMPDIR/pruned" ]] && echo $ANON2 ;;
esac
exit 0
EOS
chmod +x "$BIN/docker"

run() {
    : > "$LOG"; rm -f "$TEST_TMPDIR/pruned"
    PATH="$BIN:/usr/bin:/bin" ZANVIL_DIR="$ROOT" zsh -fc \
        'source "$ZANVIL_DIR/core/ui.zsh"; source "$ZANVIL_DIR/modules/docker/docker_cleanup.zsh"; zanvil-docker-clean "$@"' \
        _ "$@" > "$TEST_TMPDIR/out" 2>&1
}

echo "dry-run"
run
check "shows 1 orphan volume (anonymous only)" 1 "$(grep -c '1 orphelin' "$TEST_TMPDIR/out")"
check "removes nothing" 0 "$(grep -cE 'prune|volume rm' "$LOG")"

echo "apply"
run --apply
check "removes exactly the listed volume" "docker volume rm $ANON1" "$(grep -E 'volume (rm|prune)' "$LOG")"

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
