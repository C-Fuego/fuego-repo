#!/usr/bin/env bash
set -Eeuo pipefail

python3 - "${1:?package directory required}/PKGBUILD" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
anchor = "conflicts=('deepseek-harness-desktop' 'dsh-desktop-linux')"
block = """# emoeem overlay: migrate installations of the former Fuego package.
conflicts=('deepseek-harness-desktop' 'dsh-desktop-linux')
provides=("dsh-desktop-linux=$pkgver")
replaces=('dsh-desktop-linux')"""
lines = text.splitlines()
if block not in text:
    if lines.count(anchor) != 1 or any(line.startswith(('provides=', 'replaces=')) for line in lines):
        sys.exit('DSH AUR metadata changed; review the package migration overlay.')
    text = text.replace(anchor + '\n', block + '\n', 1)

install_script = path.with_name('dsh-desktop-linux-bin.install')
install_text = install_script.read_text()
old_path = 'local sandbox=/opt/deepseek-harness-desktop/chrome-sandbox'
new_path = 'local sandbox=/opt/dsh-desktop-linux-bin/chrome-sandbox'
if install_text.count(old_path) == 1:
    install_script.write_text(install_text.replace(old_path, new_path, 1))
elif install_text.count(new_path) != 1:
    sys.exit('DSH install script path changed; review sandbox path overlay.')
path.write_text(text)
PY
