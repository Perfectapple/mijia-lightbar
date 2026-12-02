#!/bin/bash
# Builds a self-contained Lightbar.app: menu-bar control for the Mijia Monitor Light Bar 2.
# Needs the Xcode Command Line Tools (swiftc) and uv (https://docs.astral.sh/uv/).
#   ./build.sh            build into build/Lightbar.app
#   ./build.sh install    also copy to /Applications and launch
#   ./build.sh dist       also write dist/Lightbar-<version>-<arch>.zip
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Lightbar"
BUNDLE_ID="${BUNDLE_ID:-io.github.andyhuo520.lightbar}"
VERSION="${VERSION:-1.4.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"
PY_VERSION="3.12"
ARCH="$(uname -m)"
OUT="build"
APP="$OUT/$APP_NAME.app"
RES="$APP/Contents/Resources"

# Python must never write compiled files while we assemble the bundle: they would carry this
# machine's folder names and would not match the signature.
export PYTHONDONTWRITEBYTECODE=1

command -v uv >/dev/null || { echo "需要 uv：https://docs.astral.sh/uv/"; exit 1; }

echo "==> Compiling"
rm -rf "$OUT"
mkdir -p "$OUT"
swiftc Sources/*.swift -target "$ARCH-apple-macos13.0" -O -swift-version 5 \
  -module-name "$APP_NAME" -o "$OUT/$APP_NAME"

echo "==> Assembling $APP"
mkdir -p "$APP/Contents/MacOS" "$RES"
cp "$OUT/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD_NUMBER/" -e "s/__BUNDLE_ID__/$BUNDLE_ID/" \
  Resources/Info.plist > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp helper/helper.py "$RES/helper.py"
cp LICENSE "$RES/LICENSE" 2>/dev/null || true
"$OUT/$APP_NAME" --make-icon "$OUT/AppIcon.iconset"
iconutil -c icns "$OUT/AppIcon.iconset" -o "$RES/AppIcon.icns"

echo "==> Bundling Python $PY_VERSION + mijiaAPI"
# uv's Pythons are relocatable python-build-standalone builds, so the interpreter can live in the app.
uv python install "$PY_VERSION" >/dev/null 2>&1 || true
PY_BIN="$(uv python find --managed-python "$PY_VERSION" 2>/dev/null || uv python find "$PY_VERSION")"
PY_HOME="$(cd "$(dirname "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$PY_BIN")")/.." && pwd -P)"
[ -d "$PY_HOME/lib/python$PY_VERSION" ] || { echo "找不到可打包的 Python：$PY_HOME"; exit 1; }
BPY="$RES/python"
mkdir -p "$BPY/bin" "$BPY/lib"
cp "$PY_HOME/bin/python$PY_VERSION" "$BPY/bin/python$PY_VERSION"
# python-build-standalone links the interpreter against libpython in ../lib; without it the
# bundled Python aborts with "Library not loaded: @rpath/libpython3.12.dylib".
cp "$PY_HOME/lib/libpython$PY_VERSION.dylib" "$BPY/lib/" 2>/dev/null || true
# uv's dylib records the build machine's absolute install name; make it relocatable.
install_name_tool -id "@rpath/libpython$PY_VERSION.dylib" "$BPY/lib/libpython$PY_VERSION.dylib" 2>/dev/null || true
rsync -a \
  --exclude 'test' --exclude 'idlelib' --exclude 'tkinter' --exclude 'turtledemo' --exclude 'turtle.py' \
  --exclude 'ensurepip' --exclude 'lib2to3' --exclude 'pydoc_data' --exclude 'site-packages' \
  --exclude 'config-*' --exclude '__pycache__' --exclude '_tkinter*' --exclude '*.a' \
  "$PY_HOME/lib/python$PY_VERSION" "$BPY/lib/"
SITE="$BPY/lib/python$PY_VERSION/site-packages"
mkdir -p "$SITE"
uv pip install --quiet --python "$BPY/bin/python$PY_VERSION" --target "$SITE" "mijiaAPI>=5,<6"
# Pillow is only needed to draw QR images; Lightbar draws its own.
rm -rf "$SITE/PIL" "$SITE"/pillow* "$SITE"/Pillow* "$SITE/bin" "$SITE/Crypto/SelfTest"
# The interpreter records where it was installed on the build machine; do not ship those paths.
sed -i '' "s#$PY_HOME#/python#g" "$BPY/lib/python$PY_VERSION"/_sysconfigdata_*.py
# Precompile so nothing is ever written into the signed bundle at run time. -s/-p keep the build
# machine's folder names out of the compiled files.
find "$BPY" -name '__pycache__' -type d -prune -exec rm -rf {} +
"$BPY/bin/python$PY_VERSION" -I -m compileall -q -f --invalidation-mode unchecked-hash \
  -s "$(pwd -P)/$RES" -p "/Lightbar" "$BPY/lib" "$RES/helper.py" >/dev/null
"$BPY/bin/python$PY_VERSION" -I -c "import mijiaAPI, requests, Crypto, qrcode; print('    mijiaAPI', mijiaAPI.__version__)"

echo "==> Signing"
find "$BPY" -type f \( -name '*.so' -o -name '*.dylib' \) -print0 | xargs -0 -n 20 codesign --force --sign - 2>/dev/null
codesign --force --sign - "$BPY/bin/python$PY_VERSION"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
du -sh "$APP" | awk '{print "    size " $1}'
if /usr/bin/grep -rqaF -e "$HOME" "$APP"; then
  echo "!! the bundle contains this machine's home path:"
  /usr/bin/grep -rlaF -e "$HOME" "$APP" | head -5
  exit 1
fi

if [ "${1:-}" = "dist" ]; then
  mkdir -p dist
  ZIP="dist/$APP_NAME-$VERSION-$ARCH.zip"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  ls -lh "$ZIP" | awk '{print "==> " $9 " (" $5 ")"}'
fi

if [ "${1:-}" = "install" ]; then
  echo "==> Installing to /Applications"
  pkill -x "$APP_NAME" 2>/dev/null || true
  sleep 1
  rm -rf "/Applications/$APP_NAME.app"
  ditto "$APP" "/Applications/$APP_NAME.app"
  open "/Applications/$APP_NAME.app"
fi
echo "==> Done: $APP"
