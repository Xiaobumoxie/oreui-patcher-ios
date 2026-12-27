#!/bin/sh
# Build OreUI Patcher.app and package it as an IPA.
# Runs on the iPad itself (clang from roothide repo + theos iPhoneOS SDK).
set -e

SRC=$(cd "$(dirname "$0")" && pwd)
SDK=${SDK:-/var/mobile/sdk/iPhoneOS16.5.sdk}
OUT=${OUT:-$SRC/build}
APP_NAME="OreUI Patcher"
BUNDLE="$OUT/Payload/$APP_NAME.app"

rm -rf "$OUT"
mkdir -p "$BUNDLE"

UTI_FLAGS=""
if [ -d "$SDK/System/Library/Frameworks/UniformTypeIdentifiers.framework" ]; then
    # iOS 14+ 文档选择器用 UTType；iOS 12/13 仍走旧 API，所以必须弱链接
    UTI_FLAGS="-weak_framework UniformTypeIdentifiers"
fi

echo "== compiling =="
clang -target arm64-apple-ios12.0 \
      -isysroot "$SDK" \
      -fobjc-arc -O2 -Wall \
      -Wl,-dead_strip \
      -I "$SRC/core" \
      "$SRC/app/main.m" "$SRC/app/OPShaderSupport.m" \
      "$SRC/core/macho.c" "$SRC/core/zipipa.c" "$SRC/core/inject.c" \
      "$SRC/core/material_probe.c" "$SRC/core/material_convert.c" \
      -framework UIKit -framework Foundation -framework CoreGraphics -framework QuartzCore -framework ImageIO \
      -framework Security \
      $UTI_FLAGS \
      -lz \
      -o "$BUNDLE/OreUIPatcher"

cp "$SRC/app/Info.plist" "$BUNDLE/Info.plist"
printf 'APPL????' > "$BUNDLE/PkgInfo"

echo "== icons =="
ICONS="$SRC/app/icons"
[ -f "$ICONS/icon_120.png" ] && cp "$ICONS/icon_120.png" "$BUNDLE/AppIcon60x60@2x.png"
[ -f "$ICONS/icon_180.png" ] && cp "$ICONS/icon_180.png" "$BUNDLE/AppIcon60x60@3x.png"
[ -f "$ICONS/icon_152.png" ] && cp "$ICONS/icon_152.png" "$BUNDLE/AppIcon76x76@2x~ipad.png"
[ -f "$ICONS/icon_167.png" ] && cp "$ICONS/icon_167.png" "$BUNDLE/AppIcon83.5x83.5@2x~ipad.png"
# iOS 12 能装的 iPad 都是 @2x，76x76@1x 无人引用；AppIcon1024 只用于 App Store 资料，
# Info.plist 没有引用它，不打进安装包。
[ -f "$ICONS/icon_40.png" ]  && cp "$ICONS/icon_40.png"  "$BUNDLE/AppIcon20x20@2x.png"
[ -f "$ICONS/icon_58.png" ]  && cp "$ICONS/icon_58.png"  "$BUNDLE/AppIcon29x29@2x.png"
[ -f "$ICONS/icon_87.png" ]  && cp "$ICONS/icon_87.png"  "$BUNDLE/AppIcon29x29@3x.png"
[ -f "$ICONS/icon_80.png" ]  && cp "$ICONS/icon_80.png"  "$BUNDLE/AppIcon40x40@2x.png"
[ -f "$ICONS/github.png" ] && cp "$ICONS/github.png" "$BUNDLE/GitHub.png"
for d in "$SRC/app/lproj/"*.lproj; do [ -d "$d" ] && cp -R "$d" "$BUNDLE/"; done

echo "== languages =="
rm -rf "$BUNDLE/Langs"
mkdir -p "$BUNDLE/Langs"
cp "$SRC/app/lang/"*.strings "$BUNDLE/Langs/" 2>/dev/null || true
ls "$BUNDLE/Langs" | tr "\n" " "
echo

echo "== dylibs =="
mkdir -p "$BUNDLE/Dylibs"
for d in HyniSign libhynisloader HyniSwizzleFPS; do
    if [ -f "$SRC/dylibs/$d.dylib" ]; then
        cp "$SRC/dylibs/$d.dylib" "$BUNDLE/Dylibs/$d.dylib"
        command -v ldid >/dev/null 2>&1 && ldid -S "$BUNDLE/Dylibs/$d.dylib"
        echo "  bundled $d.dylib"
    fi
done

echo "== strip =="
STRIP=$(command -v llvm-strip 2>/dev/null || true)
if [ -z "$STRIP" ]; then
    for s in /usr/lib/llvm-*/bin/llvm-strip; do
        if [ -x "$s" ]; then STRIP="$s"; break; fi
    done
fi
if [ -n "$STRIP" ]; then
    "$STRIP" --strip-all "$BUNDLE/OreUIPatcher"
    echo "  stripped OreUIPatcher"
else
    echo "  warning: llvm-strip not found; binary left unstripped"
fi

echo "== signing (ad-hoc, for testing on jailbroken device) =="
if command -v ldid >/dev/null 2>&1; then
    ldid -S "$BUNDLE/OreUIPatcher"
else
    echo "warning: ldid not found, binary is unsigned"
fi

echo "== packaging =="
cd "$OUT"
rm -f "$SRC/OreUIPatcher.ipa"
zip -qry -9 "$SRC/OreUIPatcher.ipa" Payload
echo "== done: $SRC/OreUIPatcher.ipa =="
ls -la "$SRC/OreUIPatcher.ipa"
