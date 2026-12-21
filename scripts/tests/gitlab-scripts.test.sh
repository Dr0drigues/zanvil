#!/usr/bin/env bash
# Checks scripts/trigger-jobs.sh and scripts/clone-projects.sh against a fake GitLab API:
# an error object stops the pagination (it used to loop forever), and trigger-jobs plays only
# the job of the latest pipeline of each ref (old pipelines keep their manual jobs forever).
# Fake curl on PATH, no network. A runaway loop is cut after 30 calls and shows in the count.
# Usage: scripts/tests/gitlab-scripts.test.sh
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
LOG="$TEST_TMPDIR/curl.log"
mkdir -p "$BIN"
# Fake curl: logs "<method> <url>", answers from FAKE_API (error | jobs)
cat > "$BIN/curl" <<'EOS'
#!/usr/bin/env bash
cat > /dev/null
method=GET url=
for a in "$@"; do
    case "$a" in POST) method=POST ;; -I) method=HEAD ;; http*) url="$a" ;; esac
done
echo "$method $url" >> "$FAKE_LOG"
[[ $(wc -l < "$FAKE_LOG") -gt 30 ]] && { echo '[]'; exit 0; }  # runaway guard
[[ "$method" == HEAD ]] && { printf 'x-total: 1\r\n'; exit 0; }
if [[ "$FAKE_API" == error ]]; then echo '{"message":"401 Unauthorized"}'; exit 0; fi
case "$method $url" in
    "POST "*/play) echo '{"id":1}' ;;
    *"/jobs?"*"page=1") cat <<'JSON'
[{"id":31,"name":"build","status":"manual","ref":"main","pipeline":{"id":300}},
 {"id":30,"name":"deploy-prd","status":"manual","ref":"main","pipeline":{"id":300}},
 {"id":25,"name":"deploy-prd","status":"manual","ref":"feat/x","pipeline":{"id":250}},
 {"id":20,"name":"deploy-prd","status":"manual","ref":"main","pipeline":{"id":200}}]
JSON
    ;;
    *"/projects?"*"page=1")
        [[ "$FAKE_API" == projects ]] || { echo '[]'; exit 0; }
        desc=$(printf 'x%.0s' {1..400})  # base64 row well over the 255-byte BSD xargs -I limit
        echo "[{\"path_with_namespace\":\"g/api\",\"ssh_url_to_repo\":\"git@gitlab.example.invalid:g/api.git\",\"http_url_to_repo\":\"https://gitlab.example.invalid/g/api.git\",\"description\":\"$desc\"}]" ;;
    *"/pipelines/latest?ref=main") echo '{"id":300}' ;;
    *"/pipelines/latest?ref=feat%2Fx") echo '{"id":260}' ;;
    *) echo '[]' ;;
esac
EOS
chmod +x "$BIN/curl"
[[ "$(PATH="$BIN:$PATH" command -v curl)" == "$BIN/curl" ]] || { echo "real curl reachable: abort" >&2; exit 2; }

export PATH="$BIN:$PATH" FAKE_LOG="$LOG" GITLAB_BASE_DOMAIN=gitlab.example.invalid GITLAB_TOKEN=fake GITLAB_IGNORE_SSL=false

run() {  # run <FAKE_API> <script> <args...>: sets rc, calls
    : > "$LOG"
    FAKE_API="$1" bash "$ROOT/scripts/$2" "${@:3}" < /dev/null > "$TEST_TMPDIR/out" 2>&1
    rc=$?
    calls=$(wc -l < "$LOG" | tr -d ' ')
}

echo "trigger-jobs: API error stops the scan"
run error trigger-jobs.sh -P 42 -j deploy-prd -f
check "project mode exits non-zero" 1 "$rc"
check "project mode makes a single call" 1 "$calls"
check "project mode reports the API message" 1 "$(grep -c '401 Unauthorized' "$TEST_TMPDIR/out")"
run error trigger-jobs.sh -g 7 -j deploy-prd -f
check "group mode exits non-zero" 1 "$rc"
check "group mode makes a single call" 1 "$calls"

echo "trigger-jobs: only the latest pipeline of each ref"
run jobs trigger-jobs.sh -P 42 -j deploy-prd -f
check "exits 0" 0 "$rc"
check "plays job 30 only" "POST https://gitlab.example.invalid/api/v4/projects/42/jobs/30/play" \
    "$(grep '^POST' "$LOG")"
check "no 'created' scope" 0 "$(grep -c 'scope\[\]=created' "$LOG")"

echo "clone-projects: API error stops the pagination"
run error clone-projects.sh 7 - --dry-run
check "exits non-zero" 1 "$rc"
check "single page requested" 1 "$(grep -c '^GET' "$LOG")"
check "reports the API message" 1 "$(grep -c '401 Unauthorized' "$TEST_TMPDIR/out")"

echo "clone-projects: --parallel N with method and depth after it"
# Fake git: logs its arguments, clones nothing.
printf '#!/usr/bin/env bash\necho "$*" >> "$FAKE_GIT_LOG"\n' > "$BIN/git"
chmod +x "$BIN/git"
export FAKE_GIT_LOG="$TEST_TMPDIR/git.log"
: > "$FAKE_GIT_LOG"
mkdir -p "$TEST_TMPDIR/work"
(cd "$TEST_TMPDIR/work" && run projects clone-projects.sh 7 - --parallel 2 ssh shallow; echo "$rc" > "$TEST_TMPDIR/rc")
check "exits 0" 0 "$(cat "$TEST_TMPDIR/rc")"
check "runs 2 in parallel" 1 "$(grep -c 'x2' "$TEST_TMPDIR/out")"
check "clones the long row over ssh, shallow" \
    "clone --quiet --depth 1 git@gitlab.example.invalid:g/api.git g/api" "$(cat "$FAKE_GIT_LOG")"

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
