#!/bin/sh
set -eu

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v cmake >/dev/null || { echo 'error: CMake is required to build Osmium (brew install cmake).'; exit 1; }

src="$PROJECT_DIR/engine"
build="$TARGET_TEMP_DIR/osmium-engine"
archs=$(printf '%s' "$ARCHS" | tr ' ' ';')
cmake -S "$src" -B "$build" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_SYSROOT="$SDKROOT" -DCMAKE_OSX_ARCHITECTURES="$archs" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET"
cmake --build "$build" --target osmium_mac_engine --parallel

frameworks="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
mkdir -p "$frameworks"
engine="$frameworks/libosmium_mac_engine.dylib"
cp "$build/libosmium_mac_engine.dylib" "$engine"
if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ]; then
    /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$engine"
fi
