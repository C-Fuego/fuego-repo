#!/usr/bin/env bash
set -Eeuo pipefail

python3 - "${1:?package directory required}/PKGBUILD" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
# libzip needs the shared system target, while Azahar's seekable API requires
# its bundled zstd_seekable implementation. Keep that helper and link it to
# the bundled static zstd library.
libzip_fix = "  sed -i 's/set(zstd_TARGET zstd::libzstd_static)/set(zstd_TARGET zstd::libzstd_shared)/' externals/libzip/CMakeLists.txt\n"
seekable_fix = '''  # emoeem overlay: retain bundled seekable zstd while using system zstd for libzip.
  python3 - <<'PYZSTD'
from pathlib import Path
path = Path("externals/CMakeLists.txt")
text = path.read_text()
old = """if(USE_SYSTEM_ZSTD)
 find_package(zstd REQUIRED)

 add_library(citra_zstd INTERFACE)
"""
new = """if(USE_SYSTEM_ZSTD)
 find_package(zstd REQUIRED)

 # The application uses zstd_seekable.h, which is not installed by Arch's
 # zstd package. Build Azahar's pinned seekable shim against bundled zstd.
 set(ZSTD_BUILD_CONTRIB OFF CACHE BOOL "" FORCE)
 set(ZSTD_LEGACY_SUPPORT OFF CACHE BOOL "" FORCE)
 set(ZSTD_BUILD_PROGRAMS OFF CACHE BOOL "" FORCE)
 set(ZSTD_BUILD_SHARED OFF CACHE BOOL "" FORCE)
 set(ZSTD_BUILD_TESTS OFF CACHE BOOL "" FORCE)
 add_subdirectory(zstd/build/cmake EXCLUDE_FROM_ALL)
 target_include_directories(libzstd_static INTERFACE
   ${CMAKE_SOURCE_DIR}/externals/zstd/lib
   ${CMAKE_SOURCE_DIR}/externals/zstd/lib/common)
 add_library(zstd_seekable STATIC
   zstd/contrib/seekable_format/zstdseek_compress.c
   zstd/contrib/seekable_format/zstdseek_decompress.c)
 target_include_directories(zstd_seekable PUBLIC
   zstd/contrib/seekable_format
   zstd/lib/common)
 target_link_libraries(zstd_seekable PUBLIC libzstd_static)

 add_library(citra_zstd INTERFACE)
 target_link_libraries(citra_zstd INTERFACE zstd_seekable)
"""
if text.count(old) != 1:
    raise SystemExit("Azahar system zstd block changed; review seekable compatibility patch")
path.write_text(text.replace(old, new, 1))
PYZSTD
'''
if seekable_fix not in text:
    anchor = '  git submodule update --init --recursive\n'
    if text.count(anchor) != 1:
        sys.exit('azaharplus-git: submodule initialization changed; review zstd fixes.')
    text = text.replace(anchor, anchor + '  # emoeem overlay: link bundled libzip to system zstd and build seekable helper.\n' + libzip_fix + seekable_fix, 1)
elif libzip_fix not in text:
    anchor = '  git submodule update --init --recursive\n'
    if text.count(anchor) != 1:
        sys.exit('azaharplus-git: submodule initialization changed; review libzip fix.')
    text = text.replace(anchor, anchor + libzip_fix, 1)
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
