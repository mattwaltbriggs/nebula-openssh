#!/bin/sh
# Cross-builds Pillow for the Nebula pad's Entware Python 3.14.
#
# Target ABI: MIPS32r2 little-endian, soft-float, glibc 2.27 (the Entware
# runtime under /usr/data/opt/lib, not the 2.29 system libc), CPython 3.14.
# The resulting modules are named *.cpython-314-mipsel-linux-gnu.so.
#
# Needs curl, tar and python3 on the build machine. Zig supplies the target
# libc; no MIPS toolchain or Docker is required.
#
# Usage:
#   build/build-pillow.sh
#   WORK=/path/to/work JOBS=8 build/build-pillow.sh
#
# The staged result is $WORK/out/PIL plus Pillow-$PILLOW_VER.dist-info.
set -e

PILLOW_VER="${PILLOW_VER:-13.0.0}"
PY_DEV_VER="${PY_DEV_VER:-3.14.7-2}"
ZLIB_VER="${ZLIB_VER:-1.3.1}"
JPEG_VER="${JPEG_VER:-9f}"
ZIG_VER="${ZIG_VER:-0.17.1}"

WORK="${WORK:-$HOME/nebula-pillow}"
SRC="$WORK/src"
OUT="$WORK/out"
ZIG="$WORK/zig/zig"

JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"

mkdir -p "$SRC" "$OUT"
rm -rf "$OUT/PIL" "$OUT/Pillow-$PILLOW_VER.dist-info"
mkdir -p "$OUT/PIL"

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

CC="$ZIG cc -target mipsel-linux-gnueabi.2.27 -mcpu=mips32r2 -msoft-float"
AR="$ZIG ar"

# --- Python and Python.h for the target -----------------------------------
# Entware's python3-dev package carries the exact pyconfig.h and headers the
# pad's interpreter was built with. Using them avoids guessing the ABI.
if [ ! -f "$WORK/pyheaders/pyconfig.h" ]; then
	echo "fetching Entware python3-dev $PY_DEV_VER"
	IPK="python3-dev_${PY_DEV_VER}_mipsel-3.4.ipk"
	curl -fSLo "$SRC/$IPK" "http://bin.entware.net/mipselsf-k3.4/$IPK"
	rm -rf "$SRC/pydev"
	mkdir -p "$SRC/pydev"
	# The .ipk is a gzipped tar holding control.tar.gz and data.tar.gz.
	tar -xzf "$SRC/$IPK" -C "$SRC/pydev"
	tar -xzf "$SRC/pydev/data.tar.gz" -C "$SRC/pydev"
	cp -R "$SRC/pydev/opt/include/python3.14" "$WORK/pyheaders"
fi

# --- zlib -----------------------------------------------------------------
# Built by hand: zlib's configure wants to run target binaries.
cd "$SRC"
if [ ! -d "zlib-$ZLIB_VER" ]; then
	[ -f "zlib-$ZLIB_VER.tar.gz" ] ||
		curl -fSLo "zlib-$ZLIB_VER.tar.gz" "https://zlib.net/fossils/zlib-$ZLIB_VER.tar.gz"
	tar -xzf "zlib-$ZLIB_VER.tar.gz"
fi
cd "zlib-$ZLIB_VER"
rm -f ./*.o libz.a
for f in adler32 compress crc32 deflate gzclose gzlib gzread gzwrite \
	infback inffast inflate inftrees trees uncompr zutil; do
	$CC -O2 -fPIC -DHAVE_UNISTD_H -c "$f.c" -o "$f.o"
done
$AR rcs libz.a ./*.o

# --- libjpeg (IJG 9) ------------------------------------------------------
cd "$SRC"
if [ ! -d "jpeg-$JPEG_VER" ]; then
	[ -f "jpegsrc.v$JPEG_VER.tar.gz" ] ||
		curl -fSLo "jpegsrc.v$JPEG_VER.tar.gz" "https://www.ijg.org/files/jpegsrc.v$JPEG_VER.tar.gz"
	tar -xzf "jpegsrc.v$JPEG_VER.tar.gz"
fi
cd "jpeg-$JPEG_VER"
if [ ! -f Makefile ]; then
	CC="$CC" CFLAGS="-O2 -fPIC" ./configure \
		--host=mipsel-linux-gnueabi --disable-shared --enable-static
fi
# The sample apps need a target libc to link; the library itself is enough.
make -j"$JOBS" libjpeg.la >/dev/null 2>&1 || make -j"$JOBS" >/dev/null 2>&1 || true
[ -f jdmarker.o ] || { echo "libjpeg build failed" >&2; exit 1; }
# libtool's archive is empty when driven by Zig, so assemble it here from the
# library objects only (the command-line apps also leave .o files behind).
LIBSRCS=$(awk '
	/^LIBSOURCES = / { inlist = 1; sub(/^LIBSOURCES = /, "") }
	inlist {
		cont = ($0 ~ /\\$/)
		sub(/\\[ \t]*$/, "")
		printf "%s ", $0
		if (!cont) exit
		next
	}' Makefile)
JPEG_OBJS=
for c in $LIBSRCS; do
	o="${c%.c}.o"
	[ -f "$o" ] && JPEG_OBJS="$JPEG_OBJS $o"
done
[ -n "$JPEG_OBJS" ] || { echo "no libjpeg objects found" >&2; exit 1; }
# shellcheck disable=SC2086
rm -f libjpeg-nebula.a
$AR rcs libjpeg-nebula.a $JPEG_OBJS

# --- Pillow --------------------------------------------------------------
cd "$SRC"
if [ ! -d "pillow-$PILLOW_VER" ]; then
	URL=$(python3 - "$PILLOW_VER" <<'PY'
import json, sys, urllib.request
ver = sys.argv[1]
data = json.load(urllib.request.urlopen(f"https://pypi.org/pypi/pillow/{ver}/json"))
print(next(f["url"] for f in data["urls"] if f["packagetype"] == "sdist"))
PY
	)
	curl -fSLo "pillow-$PILLOW_VER.tar.gz" "$URL"
	tar -xzf "pillow-$PILLOW_VER.tar.gz"
fi
cd "pillow-$PILLOW_VER"

# setup.py owns the source lists; keep the build in sync with it rather than
# copying a list that goes stale. src/_imaging.c is not in either tuple.
python3 - <<'PY' >"$OUT/sources.txt"
import ast
tree = ast.parse(open("setup.py").read())
names = ("_IMAGING", "_LIB_IMAGING")
vals = {}
for node in ast.walk(tree):
    if isinstance(node, ast.Assign) and len(node.targets) == 1:
        target = node.targets[0]
        if isinstance(target, ast.Name) and target.id in names:
            vals[target.id] = ast.literal_eval(node.value)
print("src/_imaging.c")
for name in vals["_IMAGING"]:
    print(f"src/{name}.c")
for name in vals["_LIB_IMAGING"]:
    print(f"src/libImaging/{name}.c")
print("src/libImaging/Mode.c")
PY

$CC -O2 -fPIC -shared \
	-I "$WORK/pyheaders" \
	-I "$PWD/src" -I "$PWD/src/libImaging" \
	-I "$SRC/jpeg-$JPEG_VER" -I "$SRC/zlib-$ZLIB_VER" \
	-DHAVE_LIBZ -DHAVE_LIBJPEG -DPILLOW_VERSION="\"$PILLOW_VER\"" \
	$(sed "s|^|$PWD/|" "$OUT/sources.txt") \
	"$SRC/jpeg-$JPEG_VER/libjpeg-nebula.a" "$SRC/zlib-$ZLIB_VER/libz.a" \
	-lm -o "$OUT/PIL/_imaging.cpython-314-mipsel-linux-gnu.so"

$CC -O2 -fPIC -shared -I "$WORK/pyheaders" \
	src/_imagingmath.c -lm \
	-o "$OUT/PIL/_imagingmath.cpython-314-mipsel-linux-gnu.so"
$CC -O2 -fPIC -shared -I "$WORK/pyheaders" \
	src/_imagingmorph.c \
	-o "$OUT/PIL/_imagingmorph.cpython-314-mipsel-linux-gnu.so"

cp -R src/PIL/. "$OUT/PIL/"

# Mark Pillow as installed so pip does not try to rebuild it on the pad.
DI="$OUT/Pillow-$PILLOW_VER.dist-info"
mkdir -p "$DI"
printf 'Metadata-Version: 2.1\nName: Pillow\nVersion: %s\n' "$PILLOW_VER" >"$DI/METADATA"
printf 'Wheel-Version: 1.0\nGenerator: nebula-cross-build\nRoot-Is-Purelib: false\nTag: cp314-cp314-linux_mipsel\n' >"$DI/WHEEL"
printf 'nebula\n' >"$DI/INSTALLER"
printf 'PIL\n' >"$DI/top_level.txt"
(
	cd "$OUT"
	find PIL -type f -print | while IFS= read -r f; do printf '%s,,\n' "$f"; done
) >"$DI/RECORD"

echo
echo "Pillow $PILLOW_VER staged in $OUT"
echo "Install on the pad (one rsync per directory so --delete stays scoped):"
echo "  rsync -a --delete -e 'ssh -p 2222' $OUT/PIL/ \\"
echo "      root@nebula.local:/usr/data/octoeverywhere-env/lib/python3.14/site-packages/PIL/"
echo "  rsync -a --delete -e 'ssh -p 2222' $OUT/Pillow-$PILLOW_VER.dist-info/ \\"
echo "      root@nebula.local:/usr/data/octoeverywhere-env/lib/python3.14/site-packages/Pillow-$PILLOW_VER.dist-info/"
echo "Then restart OctoEverywhere once and check for 'Handshake complete'."
