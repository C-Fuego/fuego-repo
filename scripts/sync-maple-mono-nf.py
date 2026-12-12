#!/usr/bin/env python3
"""Bump the Maple Mono NF package to the latest upstream release asset."""
from __future__ import annotations

import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PACKAGE = "ttf-jetbrains-maple-mono-nf-xx-xx-xx"
UPSTREAM = "SpaceTimee/Fusion-JetBrainsMapleMono"
ASSET = "JetBrainsMapleMono-NF-XX-XX-XX.zip"
PKGBUILD = ROOT / "packages" / PACKAGE / "PKGBUILD"
SRCINFO = ROOT / "packages" / PACKAGE / ".SRCINFO"


def request(url: str, token: str = "") -> bytes:
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "fuego-repo-release-sync"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=90) as response:
        return response.read()


def download_sha256(url: str, expected_size: int) -> str:
    request_obj = urllib.request.Request(url, headers={"User-Agent": "fuego-repo-release-sync"})
    digest = hashlib.sha256()
    size = 0
    with urllib.request.urlopen(request_obj, timeout=900) as response:
        while chunk := response.read(1024 * 1024):
            digest.update(chunk)
            size += len(chunk)
    if size != expected_size:
        raise ValueError(f"asset size mismatch: downloaded {size}, API says {expected_size}")
    print(f"SUMMARY downloaded {size} bytes")
    return digest.hexdigest()


def main() -> int:
    token = os.environ.get("GH_TOKEN", "")
    pinned = os.environ.get("PIN_VERSION", "").strip()
    if pinned:
        if not re.fullmatch(r"\d+\.\d+\.\d+", pinned):
            raise ValueError(f"unexpected requested tag: {pinned!r}")
        release = json.loads(request(f"https://api.github.com/repos/{UPSTREAM}/releases/tags/{pinned}", token))
    else:
        release = json.loads(request(f"https://api.github.com/repos/{UPSTREAM}/releases/latest", token))
    version = release["tag_name"]
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise ValueError(f"unexpected upstream tag: {version!r}")
    asset = next((item for item in release["assets"] if item["name"] == ASSET), None)
    if asset is None:
        raise ValueError(f"release {version} has no {ASSET}")

    pkgbuild = PKGBUILD.read_text(encoding="utf-8")
    current_match = re.search(r"(?m)^pkgver=([^\s#]+)", pkgbuild)
    if not current_match:
        raise ValueError("cannot read pkgver from PKGBUILD")
    current = current_match.group(1).strip("'\"")
    print(f"SUMMARY upstream={version} local={current}")
    if current == version:
        print("SUMMARY package is up to date")
        return 0

    digest = download_sha256(asset["browser_download_url"], asset["size"])

    new_pkgbuild, n = re.subn(r"(?m)^pkgver=[^\s#]+", f"pkgver={version}", pkgbuild)
    if n != 1:
        raise ValueError(f"expected one pkgver line, found {n}")
    new_pkgbuild, n = re.subn(r"(?m)^sha256sums=\('[0-9a-f]{64}'\)$", f"sha256sums=('{digest}')", new_pkgbuild)
    if n != 1:
        raise ValueError(f"expected one pinned sha256sums line, found {n}")
    if "${pkgver}" not in new_pkgbuild:
        raise ValueError("PKGBUILD source URL does not use pkgver")

    srcinfo = SRCINFO.read_text(encoding="utf-8")
    if srcinfo.count(current) < 2:
        raise ValueError(".SRCINFO does not include the old version in pkgver and source")
    new_srcinfo = srcinfo.replace(current, version)
    new_srcinfo, n = re.subn(r"(?m)^\tsha256sums = [0-9a-f]{64}$", f"\tsha256sums = {digest}", new_srcinfo)
    if n != 1:
        raise ValueError(f"expected one .SRCINFO checksum, found {n}")

    PKGBUILD.write_text(new_pkgbuild, encoding="utf-8")
    SRCINFO.write_text(new_srcinfo, encoding="utf-8")
    print(f"SUMMARY updated {PACKAGE}: {current} -> {version} sha256={digest}")
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
            output.write(f"changed=true\nversion={version}\nprevious={current}\n")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, KeyError, ValueError, urllib.error.URLError, json.JSONDecodeError) as exc:
        print(f"SUMMARY failed: {exc}", file=sys.stderr)
        raise SystemExit(1)
