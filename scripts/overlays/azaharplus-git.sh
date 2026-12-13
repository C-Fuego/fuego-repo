#!/usr/bin/env bash
set -Eeuo pipefail

python3 - "${1:?package directory required}/PKGBUILD" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
marker = '# emoeem overlay: use FFmpeg 7 and the repository build profile.'
if marker in text:
    sys.exit(0)

# Azahar's own seekable-zstd support (zstd_seekable.h) comes from its bundled zstd
# submodule; using the system zstd library loses that header. Keep the bundled
# zstd (default USE_SYSTEM_ZSTD=off) as the single zstd implementation, and
# disable the bundled libzip's zstd detection so a second (system) zstd is never
# pulled in, which would duplicate symbols.
replacements = {
    "  'openssl'\n": "  'openssl'\n  'ffmpeg7.1'\n  'libusb'\n",
    'build() {\n': 'build() {\n  ' + marker + '\n  export PKG_CONFIG_PATH="/usr/lib/ffmpeg7.1/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"\n',
    '  export CFLAGS+=" -fno-lto -march=native ': '  export CFLAGS+=" -fno-lto ',
    '  export CXXFLAGS+=" -fno-lto -march=native ': '  export CXXFLAGS+=" -fno-lto ',
    '    -D CMAKE_INSTALL_PREFIX=/usr \\\n': '    -D CMAKE_INSTALL_PREFIX=/usr \\\n    -D CMAKE_POLICY_VERSION_MINIMUM=3.5 \\\n',
    '  cmake --build build -j$(nproc)\n': '  cmake --build build\n',
}
for old, new in replacements.items():
    if text.count(old) != 1:
        sys.exit('azaharplus-git: AUR build recipe changed; review overlay anchor ' + repr(old))
    text = text.replace(old, new, 1)

# prepare(): disable bundled libzip zstd (avoid a second zstd alongside bundled
# Azahar zstd) and drop the submodule-presence check.
prep_anchor = '  git submodule update --init --recursive\n'
if text.count(prep_anchor) != 1:
    sys.exit('azaharplus-git: submodule initialization changed; review prepare overlay.')
prep_block = (
    "  # emoeem overlay: keep bundled zstd as the only zstd; disable libzip zstd detection.\n"
    "  sed -i 's/^add_subdirectory(libzip/set(ENABLE_ZSTD OFF CACHE BOOL \"\" FORCE)\\nadd_subdirectory(libzip/' externals/CMakeLists.txt\n"
)
text = text.replace(prep_anchor, prep_anchor + prep_block, 1)
path.write_text(text)
PY
