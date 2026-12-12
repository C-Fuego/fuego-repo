#!/usr/bin/env bash
set -Eeuo pipefail

python3 - "${1:?package directory required}" <<'PY'
from pathlib import Path
import re
import sys

package_dir = Path(sys.argv[1])
pkgbuild = package_dir / 'PKGBUILD'
text = pkgbuild.read_text()
if not re.search(r'^url=', text, re.M):
    addition = ('# emoeem overlay: include the upstream project URL in package metadata.\n'
                'url="https://osu.ppy.sh"\n')
    text, count = re.subn(r'(?m)^(arch=\([^\n]*\)\n)', lambda match: match[0] + addition, text)
    if count != 1:
        sys.exit('osu-mime: upstream architecture declaration changed; review the URL overlay.')
    pkgbuild.write_text(text)

ignore_file = package_dir / '.gitignore'
if ignore_file.is_file():
    ignore = ignore_file.read_text()
    if '!update.toml' not in ignore.splitlines():
        ignore_file.write_text(ignore.rstrip('\n') + '\n!update.toml\n')
PY
