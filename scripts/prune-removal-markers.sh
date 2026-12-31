#!/usr/bin/env bash
# Clear removal markers whose request has already been applied.
#
#   scripts/prune-removal-markers.sh <repo-root> <published-dir> [--apply]
#
# removals/<base> is a *request* ("take these names out of the published
# repository"), not a log. remove.yml replays every marker whenever the removal
# tooling itself changes, so a marker whose packages are already gone only costs
# a rescan on every replay -- and nothing ever removed the finished ones.
#
# A marker is cleared when none of its names has a package file in
# <published-dir>. It is kept when:
#   pending  -- a name is still published: the deletion is not done, and another
#               replay is the only thing that can finish it;
#   re-added -- a name is back in packages/: remove.yml refuses to delete such a
#               name, so this marker needs a human, not a replay.
set -Eeuo pipefail
export LC_ALL=C

root="${1:?usage: prune-removal-markers.sh <repo-root> <published-dir> [--apply]}"
published="${2:?usage: prune-removal-markers.sh <repo-root> <published-dir> [--apply]}"
apply=0
[[ "${3:-}" == "--apply" ]] && apply=1

markers_dir="$root/removals"
[[ -d "$markers_dir" ]] || { printf 'no removals directory under %s\n' "$root" >&2; exit 2; }
[[ -d "$published" ]] || { printf 'published directory not found: %s\n' "$published" >&2; exit 2; }

# Every pkgbase/pkgname the source tree still builds.
declare -A in_source=()
shopt -s nullglob
for srcinfo in "$root"/packages/*/.SRCINFO; do
    in_source["$(basename "$(dirname "$srcinfo")")"]=1
    while IFS= read -r declared; do
        [[ -n "$declared" ]] && in_source["$declared"]=1
    done < <(awk -F ' = ' '$1 == "pkgbase" || $1 == "pkgname" { print $2 }' "$srcinfo")
done

kept=0
cleared=()
for marker in "$markers_dir"/*; do
    name="$(basename "$marker")"
    [[ "$name" == ".gitkeep" ]] && continue
    [[ -f "$marker" ]] || continue
    status="applied"
    while IFS= read -r package; do
        package="${package//[[:space:]]/}"
        [[ -n "$package" ]] || continue
        if [[ -n "${in_source[$package]:-}" ]]; then
            status="re-added"
            break
        fi
        # Package files are <pkgname>-<pkgver>-<pkgrel>-<arch>.pkg.tar.zst, so
        # "-" followed by a digit separates name from version: a marker for
        # mpv-emo cannot be satisfied by mpv-emo-git.
        files=("$published/$package"-[0-9]*.pkg.tar.zst)
        if (( ${#files[@]} > 0 )); then
            status="pending"
            break
        fi
    done <"$marker"
    case "$status" in
        applied)
            if (( apply )); then
                rm -f -- "$marker"
            fi
            cleared+=("$name")
            printf 'CLEAR %s\n' "$name"
            ;;
        pending)
            kept=$((kept + 1))
            printf 'KEEP %s (still published)\n' "$name"
            ;;
        re-added)
            kept=$((kept + 1))
            printf 'KEEP %s (back in packages/; delete the marker by hand)\n' "$name"
            ;;
    esac
done
shopt -u nullglob

verb='Cleared'
(( apply )) || verb='Would clear'
printf '%s %d applied marker(s); kept %d.\n' "$verb" "${#cleared[@]}" "$kept"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
        printf '\n### Removal markers\n\n'
        printf -- '- %s %d applied marker(s), %d kept\n' "$verb" "${#cleared[@]}" "$kept"
        if (( ${#cleared[@]} > 0 )); then
            printf -- '- %s\n' "${cleared[@]}"
        fi
    } >>"$GITHUB_STEP_SUMMARY"
fi
