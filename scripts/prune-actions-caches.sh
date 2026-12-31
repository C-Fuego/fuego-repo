#!/usr/bin/env bash
# Delete superseded GitHub Actions cache generations.
#
# A repository keeps every cache key it ever saved until it is evicted: editing
# a package's PKGBUILD (or a build script in the key) creates a *new* key, and
# the previous one lingers. Those old entries consume the 10 GiB per-repository
# cache budget, which then evicts caches that are still useful and causes cache
# thrashing (GitHub starts evicting, oldest first, as soon as the budget is
# hit). This prunes the older generations so only the newest per logical family
# survives.
#
#   scripts/prune-actions-caches.sh                 # dry run: list what it would delete
#   scripts/prune-actions-caches.sh --apply         # actually delete
#   scripts/prune-actions-caches.sh --max-delete 20 # cap deletions (default 50)
#
# A "family" is a cache key with its trailing content hash removed:
#   sources-v4-3-standard-dsh-desktop-linux-bin-<hash> -> sources-v4-3-standard-dsh-desktop-linux-bin
#   pacman-v3-3-standard-<hash>                        -> pacman-v3-3-standard
# The newest entry in each family (by creation time) is always kept.
set -Eeuo pipefail

repo="${GITHUB_REPOSITORY:-}"
apply=0
max_delete=50

while (( $# )); do
    case "$1" in
        --repo) repo="$2"; shift 2 ;;
        --apply) apply=1; shift ;;
        --max-delete) max_delete="$2"; shift 2 ;;
        -h | --help) sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
done
[[ -n "$repo" ]] || { printf 'repository not set (use --repo or GITHUB_REPOSITORY)\n' >&2; exit 2; }
command -v gh >/dev/null 2>&1 || { printf 'gh is required\n' >&2; exit 1; }

work="$(mktemp)"; trap 'rm -f "$work"' EXIT
gh api --paginate "repos/${repo}/actions/caches?per_page=100" \
    --jq '.actions_caches[] | [.id, .key, .size_in_bytes, .created_at] | @tsv' > "$work"

human() { awk -v b="$1" 'BEGIN{ if (b>=1073741824) printf "%.2f GiB", b/1073741824; else printf "%.0f MiB", b/1048576 }'; }

if [[ ! -s "$work" ]]; then
    printf 'No caches to inspect.\n'
    exit 0
fi

# family -> newest id / newest created_at / newest size, plus a full pass later.
declare -A newest_id newest_at
total=0
while IFS=$'\t' read -r id key bytes created; do
    [[ -n "$id" ]] || continue
    total=$((total + bytes))
    if [[ "$key" =~ ^(.*)-[0-9a-f]{8,}$ ]]; then fam="${BASH_REMATCH[1]}"; else fam="$key"; fi
    if [[ -z "${newest_at[$fam]:-}" || "$created" > "${newest_at[$fam]}" ]]; then
        newest_at["$fam"]="$created"
        newest_id["$fam"]="$id"
    fi
done < "$work"

deleted_bytes=0 deleted=0 skipped_missing=0
while IFS=$'\t' read -r id key bytes created; do
    [[ -n "$id" ]] || continue
    if [[ "$key" =~ ^(.*)-[0-9a-f]{8,}$ ]]; then fam="${BASH_REMATCH[1]}"; else fam="$key"; fi
    [[ "$id" != "${newest_id[$fam]}" ]] || continue
    if (( deleted >= max_delete )); then
        printf 'Reached --max-delete=%d; leaving the rest for the next run.\n' "$max_delete"
        break
    fi
    if (( apply )); then
        if gh api --method DELETE "repos/${repo}/actions/caches/${id}" >/dev/null 2>&1; then
            printf 'deleted  %8s  %s\n' "$(human "$bytes")" "$key"
        else
            printf 'skip     %8s  %s (already gone?)\n' "$(human "$bytes")" "$key"
            skipped_missing=$((skipped_missing + 1))
            continue
        fi
    else
        printf 'would delete  %8s  %s\n' "$(human "$bytes")" "$key"
    fi
    deleted=$((deleted + 1)); deleted_bytes=$((deleted_bytes + bytes))
done < "$work"

verb="Deleted"; (( apply )) || verb="Would delete"
printf '%s %d cache(s), %s of %s total; kept the newest of every family.\n' \
    "$verb" "$deleted" "$(human "$deleted_bytes")" "$(human "$total")"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
        printf '\n### Prune superseded Actions caches\n\n'
        printf -- '- %s %d cache(s), %s freed of %s stored\n' "$verb" "$deleted" "$(human "$deleted_bytes")" "$(human "$total")"
    } >>"$GITHUB_STEP_SUMMARY"
fi
if (( skipped_missing > 0 )); then
    printf '%d cache(s) were already gone (concurrent eviction).\n' "$skipped_missing"
fi
