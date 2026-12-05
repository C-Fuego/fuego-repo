#!/usr/bin/env bash
# 本包以 track = aur 维护,版本由 AUR 同步负责。上游 AUR 仓库自带
# .nvchecker.toml,若保留会让 check-upstream-versions 多出一个上游追踪项,
# 与 AUR 同步重复,也打破仓库只对 quirc/mpeghdec/svt-jpeg-xs-git 用
# nvchecker 的约定。这里在每次同步后把它去掉。
set -Eeuo pipefail

package_dir="${1:?usage: google-chrome-canary.sh <package-dir>}"
rm -f -- "$package_dir/.nvchecker.toml"
