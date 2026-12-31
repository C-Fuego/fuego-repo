#!/usr/bin/env bash
# prune-removal-markers.sh may only clear a marker whose packages are all gone
# from the published repository, and must never clear one whose name is still
# published or is back in packages/.
set -Eeuo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/prune-removal-markers.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

repo="$tmp/repo"
published="$tmp/published"
mkdir -p "$repo/removals" "$repo/packages/readded" "$published"

srcinfo() { # <dir> <pkgbase> <pkgname...>
    local dir="$1" base="$2"; shift 2
    {
        printf 'pkgbase = %s\n' "$base"
        for name in "$@"; do printf 'pkgname = %s\n' "$name"; done
    } > "$repo/packages/$dir/.SRCINFO"
}

printf 'gone-a\n' > "$repo/removals/gone-a"
printf 'gone-b\ngone-b-extra\n' > "$repo/removals/gone-b"
printf 'pending-pkg\n' > "$repo/removals/pending-pkg"
printf 'readded\n' > "$repo/removals/readded"
printf 'mpv-emo\n' > "$repo/removals/mpv-emo"
printf 'half-gone\nhalf-live\n' > "$repo/removals/half"
printf '' > "$repo/removals/.gitkeep"

# published files: the version separator is "-<digit>".
: > "$published/pending-pkg-1.0-1-x86_64.pkg.tar.zst"
: > "$published/half-live-2.0-1-x86_64.pkg.tar.zst"
# mpv-emo-git is a *different* package and must not keep the mpv-emo marker alive.
: > "$published/mpv-emo-git-1.0-1-x86_64.pkg.tar.zst"
srcinfo readded readded readded

printf '%s\n' 'prune-removal-markers: dry run clears nothing and reports the split'
out="$(bash "$script" "$repo" "$published")"
for name in gone-a gone-b mpv-emo; do
    grep -q "^CLEAR $name$" <<<"$out" || { printf 'FAIL: %s should have been cleared\n%s\n' "$name" "$out" >&2; exit 1; }
done
grep -q '^KEEP pending-pkg (still published)$' <<<"$out" || { printf 'FAIL: pending marker was cleared\n%s\n' "$out" >&2; exit 1; }
grep -q '^KEEP half (still published)$' <<<"$out" || { printf 'FAIL: a half-applied marker was cleared\n%s\n' "$out" >&2; exit 1; }
grep -q 'back in packages/' <<<"$out" || { printf 'FAIL: re-added marker was not explained\n' >&2; exit 1; }
for name in gone-a gone-b pending-pkg readded mpv-emo; do
    [[ -f "$repo/removals/$name" ]] || { printf 'FAIL: dry run deleted %s\n' "$name" >&2; exit 1; }
done

printf '%s\n' 'prune-removal-markers: --apply deletes exactly the applied markers'
bash "$script" "$repo" "$published" --apply >/dev/null
for name in gone-a gone-b mpv-emo; do
    [[ ! -e "$repo/removals/$name" ]] || { printf 'FAIL: %s was not deleted\n' "$name" >&2; exit 1; }
done
for name in pending-pkg readded half .gitkeep; do
    [[ -e "$repo/removals/$name" ]] || { printf 'FAIL: %s was deleted\n' "$name" >&2; exit 1; }
done

printf '%s\n' 'prune-removal-markers: a missing published directory is a hard error'
if bash "$script" "$repo" "$tmp/nope" --apply >/dev/null 2>&1; then
    printf 'FAIL: missing published directory was accepted\n' >&2
    exit 1
fi

printf '%s\n' 'All prune-removal-markers tests passed.'
