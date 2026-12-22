#!/usr/bin/env bash
# Checks that kube_switch / kube_ns change the context of the current shell only: two zsh -f
# processes share one temporary kubeconfig, a switch in one leaves the other (and the shared
# file) untouched. Real kubectl on temporary files only (config subcommands, no cluster).
# Usage: scripts/tests/kube-per-shell.test.sh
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
mkdir -p "$HOME/.kube" "$TMPDIR"
SHARED="$TEST_TMPDIR/shared.yml"
cat > "$SHARED" <<'EOF'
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
cp "$SHARED" "$TEST_TMPDIR/shared.orig"
export KUBECONFIG="$SHARED"

# Runs zsh code with the kube module loaded, like a fresh tab
in_shell() {
    ZANVIL_DIR="$ROOT" ZANVIL_MODULE_KUBE=true zsh -f -c "
        source \"$ROOT/core/ui.zsh\"; source \"$ROOT/modules/kube/kube_config.zsh\"
        $1"
}
ctx_of_new_shell() { in_shell 'command kubectl config current-context'; }

out=$(in_shell 'kube_switch app-prod >/dev/null; kube_ns web >/dev/null
    command kubectl config current-context
    command kubectl config view --minify -o "jsonpath={..namespace}"; echo
    print -r -- ${${$(command ls -ln "$KUBECONFIG")[1]}[1,10]}
    [[ "$KUBECONFIG" == "$TMPDIR"zanvil-kube-$UID/$$.* ]] && echo private
    print -r -- "$KUBECONFIG" > "'"$TEST_TMPDIR"'/private-path"
    ctx2=$(KUBECONFIG='"$SHARED"' command kubectl config current-context)
    echo "other:$ctx2"')
check "switched shell sees app-prod" "app-prod" "$(sed -n 1p <<<"$out")"
check "switched shell sees namespace web" "web" "$(sed -n 2p <<<"$out")"
check "private copy is 0600" "-rw-------" "$(sed -n 3p <<<"$out")"
check "KUBECONFIG points to the per-shell copy" "private" "$(sed -n 4p <<<"$out")"
check "shared file still on app-dev while that shell runs" "other:app-dev" "$(sed -n 5p <<<"$out")"
check "new shell keeps app-dev" "app-dev" "$(ctx_of_new_shell)"
cmp -s "$SHARED" "$TEST_TMPDIR/shared.orig" && same=yes || same=no
check "shared kubeconfig not modified" "yes" "$same"
[[ -e "$(cat "$TEST_TMPDIR/private-path")" ]] && left=present || left=absent
check "private copy removed on shell exit" "absent" "$left"
dir_mode=$(ls -ldn "${TMPDIR}zanvil-kube-$(id -u)" | cut -c1-10)
check "private dir is 0700" "drwx------" "$dir_mode"

# A copy left by a dead shell is swept on the next switch
stale="${TMPDIR}zanvil-kube-$(id -u)/999999.1"
touch "$stale"
in_shell 'kube_switch app-prod >/dev/null'
[[ -e "$stale" ]] && left=present || left=absent
check "copy of a dead shell swept" "absent" "$left"

# kube_add after a switch adds to the shared files, never persists the temporary copy
printf 'apiVersion: v1\nkind: Config\n' > "$TEST_TMPDIR/extra.yml"
out=$(in_shell 'kube_switch app-prod >/dev/null; kube_add "'"$TEST_TMPDIR"'/extra.yml" >/dev/null; print -r -- "$KUBECONFIG"')
check "kube_add after a switch extends the shared list" "$SHARED:$TEST_TMPDIR/extra.yml" "$out"
check "saved selection has no temporary copy" "$SHARED:$TEST_TMPDIR/extra.yml" "$(cat "$HOME/.kube/.kubeconfig_selection")"

# Escape hatch: the old global behavior
in_shell 'ZANVIL_KUBE_PER_SHELL=false kube_switch app-prod >/dev/null'
check "ZANVIL_KUBE_PER_SHELL=false switches every shell" "app-prod" "$(ctx_of_new_shell)"

echo
echo "  $PASS ok, $FAIL failure(s)"
[[ $FAIL -eq 0 ]]
