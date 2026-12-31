#!/usr/bin/env python3
"""Follow a GitHub release asset for one package (generic, driven by config).

The package list lives in scripts/data/release-assets.toml; adding a package
there is the only thing a new release-asset package needs. This script does the
mechanical part for a single package:

  1. resolve the newest upstream release (or PIN_VERSION)
  2. pick the asset matching the configured regex and take pkgver (and any
     extra variable such as a build number) from it
  3. if nothing moved, say so and exit 0
  4. otherwise download the asset, hash it, rewrite PKGBUILD (pkgver, extra
     variables, sha256sums) and the matching .SRCINFO, then verify the two agree

Usage: scripts/sync-release-asset.py <package> [--dry-run]
Env:   GH_TOKEN (API auth), PIN_VERSION (tag), GITHUB_OUTPUT (Actions outputs)
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import sys
import tomllib
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONFIG = ROOT / "scripts" / "data" / "release-assets.toml"
DEFAULT_TAG_REGEX = r"^v?(?P<version>[0-9][0-9A-Za-z._-]*)$"


def api(url: str, token: str = "") -> dict:
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "fuego-repo-release-sync"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=90) as response:
        return json.load(response)


def download_sha256(url: str, expected_size: int) -> str:
    req = urllib.request.Request(url, headers={"User-Agent": "fuego-repo-release-sync"})
    digest = hashlib.sha256()
    size = 0
    with urllib.request.urlopen(req, timeout=1800) as response:
        while chunk := response.read(1024 * 1024):
            digest.update(chunk)
            size += len(chunk)
    if expected_size and size != expected_size:
        raise ValueError(f"asset size mismatch: downloaded {size}, API says {expected_size}")
    print(f"SUMMARY downloaded {size} bytes")
    return digest.hexdigest()


def read_var(text: str, name: str) -> str:
    match = re.search(rf"(?m)^{re.escape(name)}=(.+)$", text)
    if not match:
        raise ValueError(f"cannot read {name} from PKGBUILD")
    return match.group(1).strip().strip("'\"")


def set_var(text: str, name: str, value: str) -> str:
    updated, count = re.subn(rf"(?m)^{re.escape(name)}=[^\s#]+", f"{name}={value}", text)
    if count != 1:
        raise ValueError(f"expected exactly one {name}= line, found {count}")
    return updated


def main(argv: list[str]) -> int:
    args = [item for item in argv if not item.startswith("--")]
    dry_run = "--dry-run" in argv
    if len(args) != 1:
        raise SystemExit("usage: sync-release-asset.py <package> [--dry-run]")
    package = args[0]

    config = tomllib.loads(CONFIG.read_text(encoding="utf-8")).get("packages", {})
    if package not in config:
        raise ValueError(f"{package} is not listed in {CONFIG.relative_to(ROOT)}")
    entry = config[package]
    upstream = entry["upstream"]
    asset_re = re.compile(entry["asset"])
    tag_re = re.compile(entry.get("tag_regex", DEFAULT_TAG_REGEX))
    fields = entry.get("fields", {})

    package_dir = ROOT / "packages" / package
    pkgbuild_path = package_dir / "PKGBUILD"
    srcinfo_path = package_dir / ".SRCINFO"
    pkgbuild = pkgbuild_path.read_text(encoding="utf-8")
    srcinfo = srcinfo_path.read_text(encoding="utf-8")

    token = os.environ.get("GH_TOKEN", "")
    pinned = os.environ.get("PIN_VERSION", "").strip()
    if pinned:
        release = api(f"https://api.github.com/repos/{upstream}/releases/tags/{pinned}", token)
    else:
        release = api(f"https://api.github.com/repos/{upstream}/releases/latest", token)
    tag = release["tag_name"]

    asset = None
    groups: dict[str, str] = {}
    for item in release.get("assets", []):
        match = asset_re.fullmatch(item["name"])
        if match:
            asset, groups = item, match.groupdict()
            break
    if asset is None:
        raise ValueError(f"release {tag} of {upstream} has no asset matching {asset_re.pattern!r}")

    if groups.get("version"):
        version = groups["version"]
    else:
        tag_match = tag_re.fullmatch(tag)
        if not tag_match:
            raise ValueError(f"tag {tag!r} does not match {tag_re.pattern!r}")
        version = tag_match.group("version")

    desired = {"pkgver": version}
    for variable, group in fields.items():
        if not groups.get(group):
            raise ValueError(f"asset {asset['name']} has no group {group!r} for {variable}")
        desired[variable] = groups[group]

    current = {name: read_var(pkgbuild, name) for name in desired}
    print(f"SUMMARY {package}: upstream={desired} local={current}")
    if current == desired:
        print(f"SUMMARY {package} is up to date")
        return 0

    digest = download_sha256(asset["browser_download_url"], asset.get("size", 0))

    new_pkgbuild = pkgbuild
    for name, value in desired.items():
        new_pkgbuild = set_var(new_pkgbuild, name, value)
    new_pkgbuild, count = re.subn(
        r"(?m)^sha256sums=\('[0-9a-f]{64}'\)$", f"sha256sums=('{digest}')", new_pkgbuild
    )
    if count != 1:
        raise ValueError(f"expected one pinned sha256sums line, found {count}")
    for name in desired:
        if f"${{{name}}}" not in new_pkgbuild:
            raise ValueError(f"PKGBUILD source does not use ${{{name}}}")

    # .SRCINFO: rewrite pkgver, the (single) release-asset source line, and the checksum.
    # The local source filename comes from the PKGBUILD declaration (which may
    # carry the version, e.g. name-${pkgver}.zip), not from the remote asset name.
    src_match = re.search(r"(?m)^source=\(\"?([^\"\s:]+)::https://github\.com/[^\"\s]+/releases/download/", pkgbuild)
    if not src_match:
        raise ValueError("cannot read the release-asset source filename from PKGBUILD")
    local_name = src_match.group(1)
    for name, value in desired.items():
        local_name = local_name.replace(f"${{{name}}}", value)
    if "$" in local_name:
        raise ValueError(f"unexpanded variable in PKGBUILD source filename: {local_name!r}")
    new_srcinfo = set_srcinfo_var(srcinfo, "pkgver", version)
    source_line = f"\tsource = {local_name}::{asset['browser_download_url']}"
    new_srcinfo, count = re.subn(r"(?m)^\tsource = \S+::https://github\.com/[^\s]+/releases/download/[^\s]+$",
                                 lambda _: source_line, new_srcinfo)
    if count != 1:
        raise ValueError(f"expected exactly one release-asset source line in .SRCINFO, found {count}")
    new_srcinfo, count = re.subn(r"(?m)^\tsha256sums = [0-9a-f]{64}$", f"\tsha256sums = {digest}", new_srcinfo)
    if count != 1:
        raise ValueError(f"expected one .SRCINFO checksum, found {count}")

    verify(new_pkgbuild, new_srcinfo, desired, digest)

    if dry_run:
        print(f"SUMMARY {package}: would update {current} -> {desired}")
        return 0

    pkgbuild_path.write_text(new_pkgbuild, encoding="utf-8")
    srcinfo_path.write_text(new_srcinfo, encoding="utf-8")
    print(f"SUMMARY {package}: {current} -> {desired} sha256={digest}")
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            output.write(f"changed=true\nversion={version}\nprevious={current['pkgver']}\n")
    return 0


def set_srcinfo_var(text: str, name: str, value: str) -> str:
    updated, count = re.subn(rf"(?m)^\t{re.escape(name)} = .+$", f"\t{name} = {value}", text)
    if count != 1:
        raise ValueError(f"expected one .SRCINFO {name} line, found {count}")
    return updated


def verify(pkgbuild: str, srcinfo: str, desired: dict[str, str], digest: str) -> None:
    if read_var(pkgbuild, "pkgver") != desired["pkgver"]:
        raise ValueError("pkgver did not move in PKGBUILD")
    for name, value in desired.items():
        if read_var(pkgbuild, name) != value:
            raise ValueError(f"{name} did not move in PKGBUILD")
    if f"sha256sums=('{digest}')" not in pkgbuild:
        raise ValueError("sha256sums did not move in PKGBUILD")
    if f"\tpkgver = {desired['pkgver']}" not in srcinfo:
        raise ValueError("pkgver did not move in .SRCINFO")
    if f"\tsha256sums = {digest}" not in srcinfo:
        raise ValueError("sha256sums did not move in .SRCINFO")
    if not re.search(r"(?m)^\tsource = \S+::https://github\.com/\S+/releases/download/\S+$", srcinfo):
        raise ValueError("source line missing from .SRCINFO")


if __name__ == "__main__":
    try:
        raise SystemExit(main(sys.argv[1:]))
    except (OSError, KeyError, ValueError, urllib.error.URLError, json.JSONDecodeError) as exc:
        print(f"SUMMARY failed: {exc}", file=sys.stderr)
        raise SystemExit(1)
