#!/usr/bin/env bash
# request-build.sh 是 build.yml 的唯一派发入口：参数只拼一份，已排队就跳过。
set -Eeuo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/request-build.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin"
export MOCK_LOG="$tmp/gh.log"
log="$MOCK_LOG"
cat >"$tmp/bin/gh" <<'MOCK'

#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_LOG"
case "${1:-}" in
  api)
    case "$2" in
      */workflows/build.yml/runs*) printf '7\tin_progress\tsha-abc\n' ;;
      */runs/7/jobs*) printf 'demo\tin_progress\nother\tcompleted\n' ;;
      *) exit 1 ;;
    esac
    ;;
  workflow) exit 0 ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$tmp/bin/gh"

printf '%s\n' 'request-build: a package already queued is skipped'
: >"$log"
out="$(GH_TOKEN=x GITHUB_REPOSITORY=o/r BUILD_QUEUE_HEAD_SHA=sha-abc PATH="$tmp/bin:$PATH" bash "$script" demo)"
grep -q 'skipping dispatch' <<<"$out" || { printf 'FAIL: queued package was not skipped: %s\n' "$out" >&2; exit 1; }
if grep -q '^workflow run' "$log"; then
    printf 'FAIL: a duplicate dispatch was issued\n' >&2
    exit 1
fi

printf '%s\n' 'request-build: an in-flight build of another commit does not suppress dispatch'
: >"$log"
cat >"$tmp/bin/gh2" <<'MOCK2'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_LOG"
case "${1:-}" in
  api)
    case "$2" in
      */workflows/build.yml/runs*) printf '7\tin_progress\tsha-old\n' ;;
      *) exit 1 ;;
    esac
    ;;
  workflow) exit 0 ;;
  *) exit 1 ;;
esac
MOCK2
chmod +x "$tmp/bin/gh2"
GH_TOKEN=x GITHUB_REPOSITORY=o/r BUILD_QUEUE_HEAD_SHA=sha-new PATH="$tmp/bin:$PATH" \
  bash -c "cp '$tmp/bin/gh2' '$tmp/bin/gh' && exec '$script' demo"
grep -q '^workflow run build.yml .* -f packages=demo' "$log" \
  || { printf 'FAIL: a build of an older commit suppressed the dispatch\n' >&2; exit 1; }
# restore the default mock for the remaining cases
cat >"$tmp/bin/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_LOG"
case "${1:-}" in
  api)
    case "$2" in
      */workflows/build.yml/runs*) printf '7\tin_progress\tsha-abc\n' ;;
      */runs/7/jobs*) printf 'demo\tin_progress\nother\tcompleted\n' ;;
      *) exit 1 ;;
    esac
    ;;
  workflow) exit 0 ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$tmp/bin/gh"

printf '%s\n' 'request-build: --no-dedupe and flags are passed through'
: >"$log"
GH_TOKEN=x GITHUB_REPOSITORY=o/r PATH="$tmp/bin:$PATH" bash "$script" \
  --no-dedupe --bump-pkgrel --partial --make-jobs 2 demo,other
grep -q '^workflow run build.yml --repo o/r --ref main -f packages=demo,other -f make_jobs=2 -f bump_pkgrel=true -f allow_partial_publish=true$' "$log" \
  || { printf 'FAIL: unexpected gh arguments: %s\n' "$(cat "$log")" >&2; exit 1; }

printf '%s\n' 'request-build: dry run prints the command without calling gh'
: >"$log"
out="$(GITHUB_REPOSITORY=o/r bash "$script" --dry-run demo)"
grep -q '^gh workflow run build.yml' <<<"$out" || { printf 'FAIL: dry run output missing\n' >&2; exit 1; }
if [[ -s "$log" ]]; then
    printf 'FAIL: dry run called gh\n' >&2
    exit 1
fi

printf '%s\n' 'All request-build tests passed.'
