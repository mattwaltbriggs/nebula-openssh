#!/bin/sh
# Cross-builds Shapely for Moonraker's system Python 3.8.
#
# Target ABI: MIPS32r2 little-endian, hard-float FP64, nan2008, glibc 2.29
# (the pad's system libc, not Entware's 2.27 libc). Shapely is pure Python and
# loads a native GEOS through ctypes, so GEOS is the only compiled piece.
#
# Needs curl, tar, python3, cmake and an LLVM strip (llvm-strip). patchelf is
# installed into a temporary venv if it is not already on PATH.
#
# Usage:
#   build/build-shapely.sh
#   WORK=/path/to/work JOBS=8 build/build-shapely.sh
#
# The staged result is $WORK/out/shapely plus Shapely-1.8.5.dist-info.
set -e

SHAPELY_VER="${SHAPELY_VER:-1.8.5}"
GEOS_VER="${GEOS_VER:-3.9.5}"
ZIG_VER="${ZIG_VER:-0.17.1}"

WORK="${WORK:-$HOME/nebula-shapely}"
SRC="$WORK/src"
OUT="$WORK/out"
ZIG="$WORK/zig/zig"

JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"

mkdir -p "$SRC" "$OUT"
rm -rf "$OUT/shapely" "$OUT/Shapely-$SHAPELY_VER.dist-info"
mkdir -p "$OUT/shapely/.libs"

# --- Zig, used as the cross compiler -------------------------------------
case "$(uname -s)-$(uname -m)" in
Darwin-arm64) ZARCH=aarch64-macos ;;
Darwin-x86_64) ZARCH=x86_64-macos ;;
Linux-x86_64) ZARCH=x86_64-linux ;;
Linux-aarch64) ZARCH=aarch64-linux ;;
*)
	echo "unsupported build host: $(uname -s) $(uname -m)" >&2
	exit 1
	;;
esac

if [ ! -x "$ZIG" ]; then
	echo "fetching zig $ZIG_VER ($ZARCH)"
	curl -fSLo "$WORK/zig.tar.xz" \
		"https://ziglang.org/download/$ZIG_VER/zig-$ZARCH-$ZIG_VER.tar.xz"
	tar -xf "$WORK/zig.tar.xz" -C "$WORK"
	mv "$WORK/zig-$ZARCH-$ZIG_VER" "$WORK/zig"
fi

# Zig 0.17.1's glibc headers reference the nan2008 MIPS stub headers but do
# not ship them. They only list hidden-symbol stubs, so the hard/soft lists
# are enough.
G="$WORK/zig/lib/libc/include/generic-glibc/gnu"
[ -f "$G/stubs-o32_hard_2008.h" ] ||
	cp "$G/stubs-o32_hard.h" "$G/stubs-o32_hard_2008.h"
[ -f "$G/stubs-o32_soft_2008.h" ] ||
	cp "$G/stubs-o32_soft.h" "$G/stubs-o32_soft_2008.h"

cat >"$WORK/zigcc" <<EOF
#!/bin/sh
exec "$ZIG" cc -target mipsel-linux-gnueabihf.2.29 -mcpu=mips32r2+nan2008 -mfp64 "\$@"
EOF
cat >"$WORK/zigcxx" <<EOF
#!/bin/sh
exec "$ZIG" c++ -target mipsel-linux-gnueabihf.2.29 -mcpu=mips32r2+nan2008 -mfp64 -fexceptions "\$@"
EOF
chmod +x "$WORK/zigcc" "$WORK/zigcxx"

# --- CMake toolchain ------------------------------------------------------
cat >"$WORK/toolchain.cmake" <<EOF
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_VERSION 1)
set(CMAKE_SYSTEM_PROCESSOR mipsel)
set(CMAKE_C_COMPILER $WORK/zigcc)
set(CMAKE_CXX_COMPILER $WORK/zigcxx)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
EOF

# --- GEOS -----------------------------------------------------------------
cd "$SRC"
if [ ! -d "geos-$GEOS_VER" ]; then
	[ -f "geos-$GEOS_VER.tar.bz2" ] ||
		curl -fSLo "geos-$GEOS_VER.tar.bz2" \
			"https://download.osgeo.org/geos/geos-$GEOS_VER.tar.bz2"
	tar -xjf "geos-$GEOS_VER.tar.bz2"
fi

GEOS_BUILD="$WORK/geos-build-$GEOS_VER"
cmake -S "$SRC/geos-$GEOS_VER" -B "$GEOS_BUILD" \
	-DCMAKE_TOOLCHAIN_FILE="$WORK/toolchain.cmake" \
	-DCMAKE_BUILD_TYPE=Release \
	-DBUILD_SHARED_LIBS=ON \
	-DBUILD_TESTING=OFF \
	-DBUILD_BENCHMARKS=OFF \
	-DBUILD_DOCUMENTATION=OFF \
	-DCMAKE_INSTALL_RPATH='$ORIGIN' \
	-DCMAKE_BUILD_WITH_INSTALL_RPATH=ON \
	-DCMAKE_CXX_FLAGS='-include cstddef -include cstdint'
cmake --build "$GEOS_BUILD" --target geos geos_c -j "$JOBS"

GEOS_LIB="$GEOS_BUILD/lib"
GEOS_SO="$GEOS_LIB/libgeos.so.$GEOS_VER"
GEOS_C_SO=$(find "$GEOS_LIB" -maxdepth 1 -type f -name 'libgeos_c.so.1.*' | head -1)
[ -x "$GEOS_SO" ] || { echo "GEOS build did not produce $GEOS_SO" >&2; exit 1; }
[ -n "$GEOS_C_SO" ] || { echo "GEOS build did not produce libgeos_c" >&2; exit 1; }

# --- Strip and fix the loader dependency ---------------------------------
# Zig's C++ glibc link records NEEDED ld.so.1, but the pad's loader is named
# ld-linux-mipsn8.so.1. Pointing at the real SONAME lets glibc reuse the
# already-loaded dynamic linker and its __tls_get_addr@GLIBC_2.3.
STRIP="${STRIP:-$(command -v llvm-strip || true)}"
if [ -z "$STRIP" ]; then
	for c in /opt/homebrew/opt/llvm/bin/llvm-strip /usr/lib/llvm-*/bin/llvm-strip; do
		[ -x "$c" ] && { STRIP="$c"; break; }
	done
fi
[ -n "$STRIP" ] || {
	echo "llvm-strip not found (install LLVM or set STRIP=...)" >&2
	exit 1
}

PATCHELF="${PATCHELF:-$(command -v patchelf || true)}"
if [ -z "$PATCHELF" ]; then
	if [ ! -x "$WORK/patchelf-venv/bin/patchelf" ]; then
		python3 -m venv "$WORK/patchelf-venv"
		"$WORK/patchelf-venv/bin/pip" install --quiet 'patchelf==0.19.3'
	fi
	PATCHELF="$WORK/patchelf-venv/bin/patchelf"
fi

for lib in "$GEOS_SO" "$GEOS_C_SO"; do
	"$STRIP" --strip-debug "$lib"
	"$PATCHELF" --replace-needed ld.so.1 ld-linux-mipsn8.so.1 "$lib"
	if "$PATCHELF" --print-needed "$lib" | grep -qx 'ld.so.1'; then
		echo "failed to replace ld.so.1 in $lib" >&2
		exit 1
	fi
	if ! "$PATCHELF" --print-needed "$lib" | grep -qx 'ld-linux-mipsn8.so.1'; then
		echo "missing ld-linux-mipsn8.so.1 dependency in $lib" >&2
		exit 1
	fi
done

cp "$GEOS_SO" "$GEOS_C_SO" "$OUT/shapely/.libs/"

# --- Shapely --------------------------------------------------------------
cd "$SRC"
if [ ! -d "Shapely-$SHAPELY_VER" ]; then
	URL=$(python3 - "$SHAPELY_VER" <<'PY'
import json, sys, urllib.request
ver = sys.argv[1]
data = json.load(urllib.request.urlopen(f"https://pypi.org/pypi/Shapely/{ver}/json"))
print(next(f["url"] for f in data["urls"] if f["packagetype"] == "sdist"))
PY
	)
	curl -fSLo "Shapely-$SHAPELY_VER.tar.gz" "$URL"
	tar -xzf "Shapely-$SHAPELY_VER.tar.gz"
fi

cp -R "$SRC/Shapely-$SHAPELY_VER/shapely/." "$OUT/shapely/"
rm -rf "$OUT/shapely/examples"
find "$OUT/shapely" -name '*.pyc' -delete
find "$OUT/shapely" -type d -name __pycache__ -prune -exec rm -rf {} +

# Mark Shapely as installed so pip does not try to rebuild it on the pad.
DI="$OUT/Shapely-$SHAPELY_VER.dist-info"
mkdir -p "$DI"
cat >"$DI/METADATA" <<EOF
Metadata-Version: 2.1
Name: Shapely
Version: $SHAPELY_VER
Summary: Geometric objects, predicates, and operations
Requires-Python: >=3.6
EOF
printf 'Wheel-Version: 1.0\nGenerator: nebula-cross-build\nRoot-Is-Purelib: false\nTag: py3-none-linux_mipsel\n' >"$DI/WHEEL"
printf 'nebula\n' >"$DI/INSTALLER"
printf 'shapely\n' >"$DI/top_level.txt"
(
	cd "$OUT"
	find shapely -type f -print | sort | while IFS= read -r f; do printf '%s,,\n' "$f"; done
) >"$DI/RECORD"

echo
echo "Shapely $SHAPELY_VER and GEOS $GEOS_VER staged in $OUT"
echo "Install on the pad:"
echo "  rsync -a --delete -e 'ssh -p 2222' $OUT/shapely/ \\"
echo "      root@nebula.local:/usr/data/moonraker/moonraker-env/lib/python3.8/site-packages/shapely/"
echo "  rsync -a --delete -e 'ssh -p 2222' $OUT/Shapely-$SHAPELY_VER.dist-info/ \\"
echo "      root@nebula.local:/usr/data/moonraker/moonraker-env/lib/python3.8/site-packages/Shapely-$SHAPELY_VER.dist-info/"
echo "Then check it with Moonraker's Python:"
echo "  /usr/data/moonraker/moonraker-env/bin/python -c \\"
echo "    'import shapely; print(shapely.__version__, shapely.geos.geos_version_string)'"
echo "Object processing runs in a subprocess, so no Moonraker restart is needed."
