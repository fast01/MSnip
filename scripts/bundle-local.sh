#!/usr/bin/env bash
# 本机本地构建脚本（bundle.sh 的 -local 版本，原 bundle.sh 保持不变）。
#
# 与 bundle.sh 的差异（为适配本地旧工具链 / CLT 16.4 + SDK 15.5）：
#   1. 完全不做 strip。旧工具链的 strip 会破坏二进制：
#      - 完整 strip：__LINKEDIT 的 fileoff 改到文件尾之外（fileoff > filesize），
#        codesign 严格校验拒绝（main executable failed strict validation）。
#      - strip -S：虽能通过签名，但产出二进制被内核 AppleSystemPolicy 拒绝启动
#        （进程被 SIGKILL，log 里 "ASP: Security policy would not allow process"）。
#      不做 strip 时 release 包约 4.2MB，接近官方 3.6MB。
#   2. 不做 indexed 本地化打包（-DMSNIP_INDEXED_LOCALIZATION / __msnip_l10n 段），
#      app 里直接放原始 Localizable.strings（sed 去注释），与 Debug 构建的加载路径一致。
#   3. 默认跳过原生液态玻璃（本机 SDK < 26 无 NSGlassEffectView，回退 NSVisualEffectView）。
#   4. 默认用本机证书签名（--local-cert 行为）。
#   5. release 保留 bundle.sh 的 release 瘦身优化标志（-Osize / 反射裁剪 / 跨模块优化 /
#      LLVM 合并 / dead_strip / -x / -exported_symbol _main 等），这些标志本身可签名、可运行。
#
# 用法：
#   bash scripts/bundle-local.sh [--arch arm64|x86_64] [--release|--debug] \
#        [--local-cert|--adhoc] [--native-glass] [--sign 证书名]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

APP_NAME="MSnip"
VERSION="1.5.6"
BUNDLE_ID="top.xy.msnip"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"
MIN_MACOS="14.0"

HOST_ARCH="$(uname -m)"
TARGET_ARCH="$HOST_ARCH"
# release 构建（-c release -Osize）；--debug 可切到 Debug 配置。
RELEASE=1
LOCAL_CERT=1
# 本机 SDK < 26 没有 NSGlassEffectView：默认跳过原生玻璃、回退 NSVisualEffectView。
NO_NATIVE_GLASS=1

while [ $# -gt 0 ]; do
    case "$1" in
        --native)     TARGET_ARCH="$HOST_ARCH"; shift ;;
        --arch)
            [ $# -ge 2 ] || { echo "❌ --arch 需要 arm64 或 x86_64" >&2; exit 1; }
            TARGET_ARCH="$2"; shift 2 ;;
        --release)    RELEASE=1; shift ;;
        --debug)      RELEASE=0; shift ;;
        --local-cert) LOCAL_CERT=1; shift ;;
        --adhoc)      LOCAL_CERT=0; shift ;;
        --native-glass) NO_NATIVE_GLASS=0; shift ;;
        --sign)
            [ $# -ge 2 ] || { echo "❌ --sign 需要证书名" >&2; exit 1; }
            export MSNIP_SIGN_IDENTITY="$2"; shift 2 ;;
        *)
            echo "❌ 未知参数: $1（支持 --native / --arch arm64|x86_64 / --release / --debug / --local-cert / --adhoc / --native-glass / --sign 证书名）" >&2
            exit 1
            ;;
    esac
done

case "$TARGET_ARCH" in
    arm64|x86_64) ;;
    *) echo "❌ 不支持的架构: ${TARGET_ARCH}（arm64 / x86_64）" >&2; exit 1 ;;
esac

echo "==> [1/4] 单文件行数守门检查 (≤ 800 行)..."
OVER_LIMIT=0
while IFS= read -r file; do
    lines=$(wc -l < "$file" | tr -d ' ')
    if [ "$lines" -gt 800 ]; then
        echo "  ❌ 超出 800 行硬护栏: $file ($lines 行)"
        OVER_LIMIT=1
    fi
done < <(find Sources -name '*.swift')
[ "$OVER_LIMIT" -eq 0 ] || exit 1
echo "  ✓ 所有 Swift 源文件均符合 ≤ 800 行护栏"

echo "==> [2/4] 构建 $([ "$RELEASE" = "1" ] && echo Release || echo Debug) 二进制..."
rm -rf "$DIST_DIR" 2>/dev/null || true
mkdir -p "$MACOS_DIR" "$RES_DIR"

BUILD_FLAGS=(--disable-sandbox --product "$APP_NAME")
if [ "$RELEASE" = "1" ]; then
    # 与 bundle.sh 相同的 release 瘦身优化（-Osize / 反射裁剪 / 跨模块优化 / LLVM 合并等）。
    # 关键区别：这些标志单独/组合都不会产生空 __LINKEDIT；真正踩坑的是 bundle.sh 里的完整 strip。
    BUILD_FLAGS+=(
        -c release -Xswiftc -Osize -Xswiftc -gnone
        -Xswiftc -Xfrontend -Xswiftc -disable-reflection-metadata
        -Xswiftc -cross-module-optimization
        -Xswiftc -Xfrontend -Xswiftc -enable-single-module-llvm-emission
        -Xswiftc -Xllvm -Xswiftc -ir-outliner
        -Xswiftc -Xllvm -Xswiftc -enable-linkonceodr-ir-outlining
        -Xswiftc -Xllvm -Xswiftc -enable-linkonceodr-outlining
        -Xswiftc -Xllvm -Xswiftc -enable-merge-functions
        -Xswiftc -Xllvm -Xswiftc -mergefunc-use-aliases
        -Xswiftc -Xllvm -Xswiftc -swiftmergefunc-threshold=3
        -Xswiftc -Xllvm -Xswiftc -enable-gvn-hoist
        -Xswiftc -Xllvm -Xswiftc -enable-gvn-sink
        -Xswiftc -Xllvm -Xswiftc -tail-merge-size=1
        -Xswiftc -Xllvm -Xswiftc -inline-threshold=0
        -Xswiftc -Xfrontend -Xswiftc -disable-incremental-llvm-codegen
        -Xswiftc -Xfrontend -Xswiftc -internalize-at-link
        -Xlinker -dead_strip -Xlinker -dead_strip_dylibs -Xlinker -x
        -Xlinker -exported_symbol -Xlinker _main
        -Xlinker -no_function_starts -Xlinker -objc_stubs_small
    )
fi
[ "$NO_NATIVE_GLASS" = "1" ] && BUILD_FLAGS+=(-Xswiftc -DMSNIP_NO_NATIVE_GLASS)
TRIPLE="${TARGET_ARCH}-apple-macosx${MIN_MACOS}"
if [ "$TARGET_ARCH" != "$HOST_ARCH" ]; then
    BUILD_FLAGS+=(--triple "$TRIPLE")
fi

swift build "${BUILD_FLAGS[@]}"
BUILT_SRC="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)/$APP_NAME"
if [ ! -f "$BUILT_SRC" ]; then
    echo "  ❌ 未找到构建产物: $BUILT_SRC" >&2
    exit 1
fi
cp "$BUILT_SRC" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
# 不做任何 strip：旧工具链的 strip（完整或 -S）会破坏二进制——完整 strip 让
# __LINKEDIT fileoff 超出文件尾（codesign 严格校验拒绝）；strip -S 虽能签名，但
# 产出的二进制会被内核 AppleSystemPolicy 拒绝启动（SIGKILL）。不减 strip 体积仍约 4.2MB。
BUILT_ARCHS="$(lipo -archs "$MACOS_DIR/$APP_NAME")"
if [ "$BUILT_ARCHS" != "$TARGET_ARCH" ]; then
    echo "  ❌ 架构校验失败：期望 ${TARGET_ARCH}，实际 $BUILT_ARCHS" >&2
    exit 1
fi
echo "  ✓ 已生成 ${TARGET_ARCH} 二进制 ($(( $(stat -f%z "$MACOS_DIR/$APP_NAME") / 1024 )) KB)"

# 防止死代码裁剪误删 Objective-C 类注册表，导致运行时 NSWindow/NSView KVO 触发 _objc_fatal
if ! otool -l "$MACOS_DIR/$APP_NAME" | awk '$1 == "sectname" && $2 == "__objc_classlist" { found = 1 } END { exit !found }'; then
    echo "  ❌ 主程序缺失 __objc_classlist 段（ObjC 类未被注册，运行时将崩溃）" >&2
    exit 1
fi

echo "==> [3/4] 生成应用图标与本地化资源..."
swift "$ROOT_DIR/scripts/generate-icon.swift" "$RES_DIR/AppIcon.icns"
for LPROJ in "$ROOT_DIR"/Resources/*.lproj; do
    LPROJ_DEST="$RES_DIR/$(basename "$LPROJ")"
    mkdir -p "$LPROJ_DEST"
    for STRINGS in "$LPROJ"/*.strings; do
        OUT="$LPROJ_DEST/$(basename "$STRINGS")"
        # 去掉整行注释与空行（与 bundle.sh 同样的处理）
        sed -e '/^\/\*.*\*\/$/d' -e '/^[[:space:]]*$/d' "$STRINGS" > "$OUT"
        SRC_N="$(plutil -p "$STRINGS" 2>/dev/null | grep -c ' => ' || true)"
        OUT_N="$(plutil -p "$OUT" 2>/dev/null | grep -c ' => ' || true)"
        if ! plutil -lint -s "$OUT" || [ "$SRC_N" = "0" ] || [ "$SRC_N" != "$OUT_N" ]; then
            echo "  ❌ 本地化文件语法错误或条目丢失: $STRINGS ($SRC_N → $OUT_N)" >&2
            exit 1
        fi
    done
done
echo "  ✓ 已编译本地化资源: $(cd "$RES_DIR" && ls -d *.lproj | tr '\n' ' ')"

echo "==> [4/4] 写入 Info.plist 并签名..."
cat > "$CONTENTS/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
        <string>zh-Hant</string>
    </array>
    <key>CFBundleAlternateNames</key>
    <array>
        <string>麦截</string>
        <string>麥截</string>
    </array>
    <key>MDItemKeywords</key>
    <string>Mac 截图工具, 截图, 截屏, 长截图, 滚动截图, 贴图, 录屏, 识字, 截图翻译, 截圖工具, 截圖, 截取螢幕, 長截圖, 捲動截圖, 貼圖, 螢幕錄影, 文字辨識, 截圖翻譯, screenshot, screen capture, scrolling screenshot, screen recording, OCR, translation</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>$MIN_MACOS</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLName</key>
            <string>$BUNDLE_ID</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>msnip</string>
            </array>
        </dict>
    </array>
    <key>NSScreenCaptureUsageDescription</key>
    <string>MSnip 需要屏幕录制权限以捕捉并冻结当前屏幕区域供你圈记和贴图。</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>MSnip 仅在你主动开启「麦克风旁白」录屏时使用麦克风录制人声。</string>
</dict>
</plist>
EOF
plutil -lint "$CONTENTS/Info.plist" >/dev/null || { echo "  ❌ Info.plist 校验失败" >&2; exit 1; }

ENTITLEMENTS="$ROOT_DIR/Resources/MSnip.entitlements"
if [ ! -f "$ENTITLEMENTS" ]; then
    echo "  ❌ 缺少签名权限声明文件: $ENTITLEMENTS" >&2
    exit 1
fi

if [ "$LOCAL_CERT" = "1" ]; then
    SIGN_ID="${MSNIP_SIGN_IDENTITY:-}"
    if [ -z "$SIGN_ID" ]; then
        DETECTED_CERT="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/PingPlace|MSnip Local Signer|Apple Development/ && !s {print $2; s=1}')"
        SIGN_ID="${DETECTED_CERT:--}"
    fi
    if [ "$SIGN_ID" != "-" ]; then
        echo "  ✓ 使用本机证书签名 ($SIGN_ID) — 仅限本机自用，升级免重授权限"
        LOCAL_SIGN=(codesign --force --options runtime --entitlements "$ENTITLEMENTS" --identifier "$BUNDLE_ID" --sign "$SIGN_ID")
        if ! "${LOCAL_SIGN[@]}" "$APP_BUNDLE"; then
            echo "  ❌ 签名失败（空 __LINKEDIT 段等二进制布局问题）。" >&2
            echo "     建议改用 Debug 配置：bash scripts/bundle-local.sh --debug --arch $TARGET_ARCH" >&2
            exit 1
        fi
        codesign --verify --strict "$APP_BUNDLE"
    else
        echo "  ✓ 未找到本机证书，回退 ad-hoc 签名"
        codesign --force --options runtime --entitlements "$ENTITLEMENTS" --identifier "$BUNDLE_ID" --sign - "$APP_BUNDLE"
    fi
else
    echo "  ✓ 使用 ad-hoc 签名"
    codesign --force --options runtime --entitlements "$ENTITLEMENTS" --identifier "$BUNDLE_ID" --sign - "$APP_BUNDLE"
fi

if ! codesign -d --entitlements - --xml "$APP_BUNDLE" 2>/dev/null | grep -q "com.apple.security.device.audio-input"; then
    echo "  ❌ 守门拦截：加固运行时缺少 com.apple.security.device.audio-input 权限声明，会导致无法申请麦克风权限" >&2
    exit 1
fi

APP_KB="$(du -sk "$APP_BUNDLE" | awk '{print $1}')"
echo ""
echo "=========================================="
echo "✅ 本地包完成！"
echo "  App 路径: $APP_BUNDLE"
echo "  配置: $([ "$RELEASE" = "1" ] && echo "Release (-Osize)" || echo "Debug")"
echo "  二进制架构: $(file "$MACOS_DIR/$APP_NAME" | sed 's/.*: //')"
echo "  App 总大小: $(du -sh "$APP_BUNDLE" | awk '{print $1}') (${APP_KB} KB)"
echo "  签名: $(codesign -dvvv "$APP_BUNDLE" 2>&1 | awk -F= '/^Authority=/{print $2; exit}')"
echo ""
echo "  提示：本机 SDK < 26，液态玻璃回退为 NSVisualEffectView；本地化直接装载原始 .strings。"
echo "        安装到 /Applications：bash scripts/install-local.sh"
echo "=========================================="