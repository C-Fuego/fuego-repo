#!/usr/bin/env bash
# 统一派发 build.yml 的唯一入口。
#
#   scripts/request-build.sh [--repo OWNER/REPO] [--ref REF]
#                            [--make-jobs N] [--bump-pkgrel] [--partial]
#                            [--dry-run] [--no-dedupe] <pkg[,pkg...]|all>
#
# 所有需要 rebuild 的地方（manage.sh、sync.yml、ABI watch 的 stale 派发）
# 都走这里，参数拼法只有一份；派发前先看 build.yml 最近 run 里这些包是否已有
# queued/in_progress 的 "Build <pkg>" job，有就跳过，避免同一 SHA 重复排队。
# 状态读不到时照常派发（重复一次比漏编便宜）。
set -Eeuo pipefail


repo="${GITHUB_REPOSITORY:-C-Fuego/fuego-repo}"
ref="main"
make_jobs="4"
bump_pkgrel="false"
partial="false"
dry_run=0
dedupe=1
packages=""

# True when a "Build <pkg>" job for one of the requested packages is already
# queued or running in a recent build.yml run. Unreadable state (no gh, no
# token, API error) returns 1 so the caller dispatches as usual: a duplicate
# run is cheaper than a missed rebuild.
build_queue_active() {
    local repo="$1" packages="$2" window runs run_id _status run_head head pkg status
    [[ -n "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ]] || return 1
    command -v gh >/dev/null 2>&1 || return 1
    # Only a build of the *same commit* counts as covering this request. An
    # in-flight build of an older commit does not contain the change being
    # dispatched (this is what makes an AUR sync of a new PKGBUILD safe: the
    # previous build's SHA differs, so it is not treated as a duplicate).
    head="${BUILD_QUEUE_HEAD_SHA:-$(git rev-parse HEAD 2>/dev/null || true)}"
    [[ -n "$head" ]] || return 1
    window="${BUILD_QUEUE_WINDOW:-86400}"
    runs="$(gh api "repos/${repo}/actions/workflows/build.yml/runs?per_page=20" \
        --jq ".workflow_runs[]
              | select((.created_at | fromdateiso8601) >= (now - ${window}))
              | [.id, .status, .head_sha] | @tsv" 2>/dev/null)" || return 1
    [[ -n "$runs" ]] || return 1
    while IFS=$'\t' read -r run_id _status run_head; do
        [[ -n "$run_id" ]] || continue
        [[ "$run_head" == "$head" ]] || continue
        while IFS=$'\t' read -r pkg status; do
            [[ -n "$pkg" ]] || continue
            case "$status" in
                queued | in_progress)
                    if [[ ",${packages}," == *",${pkg},"* ]]; then
                        return 0
                    fi
                    ;;
            esac
        done < <(gh api "repos/${repo}/actions/runs/${run_id}/jobs?per_page=100" \
            --jq '.jobs[]
                  | select(.name | startswith("Build "))
                  | [(.name | sub("^Build "; "")), .status] | @tsv' 2>/dev/null || true)
    done <<< "$runs"
    return 1
}

usage() {
    sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while (( $# )); do
    case "$1" in
        --repo) repo="$2"; shift 2 ;;
        --ref) ref="$2"; shift 2 ;;
        --make-jobs) make_jobs="$2"; shift 2 ;;
        --bump-pkgrel) bump_pkgrel="true"; shift ;;
        --partial) partial="true"; shift ;;
        --dry-run) dry_run=1; shift ;;
        --no-dedupe) dedupe=0; shift ;;
        -h | --help) usage; exit 0 ;;
        --) shift; break ;;
        -*) printf 'unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        *) break ;;
    esac
done
packages="${1:-}"
[[ -n "$packages" ]] || { usage >&2; exit 2; }
if [[ "$packages" != "all" && ! "$packages" =~ ^[A-Za-z0-9._+-]+(,[A-Za-z0-9._+-]+)*$ ]]; then
    printf 'invalid package list: %s\n' "$packages" >&2
    exit 2
fi

if (( dedupe )) && [[ "$packages" != "all" ]]; then
    if build_queue_active "$repo" "$packages"; then
        printf 'Build already queued/running for: %s (skipping dispatch)\n' "$packages"
        exit 0
    fi
fi

gh_args=(workflow run build.yml --repo "$repo" --ref "$ref"
    -f "packages=${packages}"
    -f "make_jobs=${make_jobs}")
[[ "$bump_pkgrel" == "true" ]] && gh_args+=(-f bump_pkgrel=true)
[[ "$partial" == "true" ]] && gh_args+=(-f allow_partial_publish=true)

if (( dry_run )); then
    printf 'gh %s\n' "${gh_args[*]}"
    exit 0
fi
gh "${gh_args[@]}"
