#!/usr/bin/env bash
set -Eeuo pipefail

python3 - "${1:?package directory required}/PKGBUILD" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
# libzip assumes a static zstd target whenever libzip itself is static.
# Arch provides the shared zstd target, which static libzip can also use.
libzip_fix = "  sed -i 's/set(zstd_TARGET zstd::libzstd_static)/set(zstd_TARGET zstd::libzstd_shared)/' externals/libzip/CMakeLists.txt\n"
if libzip_fix not in text:
    anchor = '  git submodule update --init --recursive\n'
    if text.count(anchor) != 1:
        sys.exit('azaharplus-git: submodule initialization changed; review libzip fix.')
    text = text.replace(anchor, anchor + '  # emoeem overlay: link bundled libzip to the system shared zstd target.\n' + libzip_fix, 1)
marker = '# emoeem overlay: use FFmpeg 7 and the repository build profile.'
if marker in text:
    if "  'zstd'\n" not in text:
        anchor = "  'libusb'\n"
        if text.count(anchor) != 1:
            sys.exit('azaharplus-git: cannot locate libusb dependency for zstd migration.')
        text = text.replace(anchor, anchor + "  'zstd'\n", 1)
    if '-D USE_SYSTEM_ZSTD=ON' not in text:
        anchor = '    -D CMAKE_POLICY_VERSION_MINIMUM=3.5 \\\n'
        if text.count(anchor) != 1:
            sys.exit('azaharplus-git: cannot locate CMake policy setting for zstd migration.')
        text = text.replace(anchor, anchor + '    -D USE_SYSTEM_ZSTD=ON \\\n', 1)
    path.write_text(text)
    sys.exit(0)

replacements = {
    "  'openssl'\n": "  'openssl'\n  'ffmpeg7.1'\n  'libusb'\n  'zstd'\n",
    'build() {\n': 'build() {\n  ' + marker + '\n  export PKG_CONFIG_PATH="/usr/lib/ffmpeg7.1/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"\n',
    '  export CFLAGS+=" -fno-lto -march=native ': '  export CFLAGS+=" -fno-lto ',
    '  export CXXFLAGS+=" -fno-lto -march=native ': '  export CXXFLAGS+=" -fno-lto ',
    '    -D CMAKE_INSTALL_PREFIX=/usr \\\n': '    -D CMAKE_INSTALL_PREFIX=/usr \\\n    -D CMAKE_POLICY_VERSION_MINIMUM=3.5 \\\n    -D USE_SYSTEM_ZSTD=ON \\\n',
    '  cmake --build build -j$(nproc)\n': '  cmake --build build\n',
}
for old, new in replacements.items():
    if text.count(old) != 1:
        sys.exit('azaharplus-git: AUR build recipe changed; review overlay anchor ' + repr(old))
    text = text.replace(old, new, 1)
path.write_text(text)
PY
