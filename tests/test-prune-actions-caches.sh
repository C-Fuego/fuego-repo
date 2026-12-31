#!/usr/bin/env bash
# prune-actions-caches.sh must delete only the older generation of a cache
# family, keep the newest, support dry-run, and honour --max-delete.
set -Eeuo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/prune-actions-caches.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export MOCK_LOG="$tmp/gh.log"

cat >"$tmp/bin/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_LOG"
if [[ "$1" == api ]]; then
    if [[ "$*" == *"--method DELETE"* ]]; then
        exit 0
    fi
    if [[ "$*" == *"actions/caches"* ]]; then
        # two families, each with an older and a newer entry
        printf '1\tpacman-v3-3-standard-aaaaaaaa\t1000\t2026-01-01T00:00:00Z\n'
        printf '2\tpacman-v3-3-standard-bbbbbbbb\t2000\t2026-01-02T00:00:00Z\n'
        printf '3\tsources-v4-3-standard-foo-cccccccc\t500\t2026-01-01T00:00:00Z\n'
        printf '4\tsources-v4-3-standard-foo-dddddddd\t900\t2026-01-03T00:00:00Z\n'
        printf '5\tsources-v4-3-standard-foo-eeeeeeee\t700\t2026-01-04T00:00:00Z\n'
        exit 0
    fi
fi
exit 0
MOCK
chmod +x "$tmp/bin/gh"

run() { PATH="$tmp/bin:$PATH" GITHUB_REPOSITORY=o/r bash "$script" "$@"; }

printf '%s\n' 'prune: dry run names the superseded caches and deletes nothing'
: >"$MOCK_LOG"
out="$(run)"
grep -q 'would delete.*pacman-v3-3-standard-aaaaaaaa' <<<"$out" || { printf 'FAIL: older pacman cache not listed\n%s\n' "$out" >&2; exit 1; }
grep -q 'would delete.*sources-v4-3-standard-foo-cccccccc' <<<"$out" || { printf 'FAIL: older sources cache not listed\n' >&2; exit 1; }
grep -q 'would delete.*sources-v4-3-standard-foo-dddddddd' <<<"$out" || { printf 'FAIL: middle sources cache not listed\n' >&2; exit 1; }
grep -q 'pacman-v3-3-standard-bbbbbbbb' <<<"$out" && { printf 'FAIL: newest pacman cache was listed for deletion\n' >&2; exit 1; }
grep -q 'sources-v4-3-standard-foo-eeeeeeee' <<<"$out" && { printf 'FAIL: newest sources cache was listed for deletion\n' >&2; exit 1; }
grep -q -- '--method DELETE' "$MOCK_LOG" && { printf 'FAIL: dry run deleted something\n' >&2; exit 1; }

printf '%s\n' 'prune: --apply deletes exactly the 3 older entries'
: >"$MOCK_LOG"
out="$(run --apply)"
for id in 1 3 4; do
    grep -q "actions/caches/$id" "$MOCK_LOG" || { printf 'FAIL: expected cache %s to be deleted\n' "$id" >&2; exit 1; }
done
for id in 2 5; do
    grep -q "actions/caches/$id" "$MOCK_LOG" && { printf 'FAIL: newest cache %s was deleted\n' "$id" >&2; exit 1; }
done
grep -q 'Deleted 3 cache(s)' <<<"$out" || { printf 'FAIL: summary wrong\n%s\n' "$out" >&2; exit 1; }

printf '%s\n' 'prune: --max-delete caps the number of deletions'
: >"$MOCK_LOG"
out="$(run --apply --max-delete 1)"
deletes="$(grep -c -- '--method DELETE' "$MOCK_LOG" || true)"
[[ "$deletes" == "1" ]] || { printf 'FAIL: expected 1 delete under cap, got %s\n' "$deletes" >&2; exit 1; }

printf '%s\n' 'All prune-actions-caches tests passed.'
