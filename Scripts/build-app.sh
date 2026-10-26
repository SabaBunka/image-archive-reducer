#!/bin/sh
set -eu

case "${1:-release}" in
    release) set -- -O ;;
    debug) set -- -Onone -g ;;
    *)
        echo "使い方: ./Scripts/build-app.sh [release|debug]" >&2
        exit 2
        ;;
esac

cd "$(dirname "$0")/.."

./Scripts/prepare-sevenzip.sh

signing_name="ImageArchiveReducer Local Development"
signing_keychain="$(security default-keychain -d user | sed 's/^[[:space:]]*"//; s/"[[:space:]]*$//')"
signing_identity="$(security find-identity -v -p codesigning "$signing_keychain" |
    awk -v name="$signing_name" 'index($0, "\"" name "\"") { print $2 }')"
if [ -z "$signing_identity" ]; then
    echo "署名証明書がありません。最初に ./Scripts/setup-signing.sh を実行してください。" >&2
    exit 1
fi

# ビルドしたアプリはプロジェクト直下に配置する。
app_bundle="$PWD/画像アーカイブ容量削減.app"

# 一時フォルダでビルド・署名・検証してから出力先に配置する。
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
staged_app="$build_dir/画像アーカイブ容量削減.app"
mkdir -p "$staged_app/Contents/MacOS"
mkdir -p "$staged_app/Contents/Helpers" "$staged_app/Contents/Resources"
cp .build/sevenzip/7zz "$staged_app/Contents/Helpers/7zz"
cp .build/sevenzip/License.txt "$staged_app/Contents/Resources/7-Zip-License.txt"

swiftc -parse-as-library "$@" -target arm64-apple-macosx13.0 \
    source.swift -o "$staged_app/Contents/MacOS/ImageArchiveReducer"

cat > "$staged_app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDisplayName</key><string>画像アーカイブ容量削減</string>
    <key>CFBundleExecutable</key><string>ImageArchiveReducer</string>
    <key>CFBundleIdentifier</key><string>local.image-archive-reducer</string>
    <key>CFBundleName</key><string>画像アーカイブ容量削減</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

xattr -cr "$staged_app"
codesign --force --sign "$signing_identity" --keychain "$signing_keychain" "$staged_app/Contents/Helpers/7zz"
codesign --force --sign "$signing_identity" --keychain "$signing_keychain" "$staged_app"
codesign --verify --deep --strict "$staged_app"
# 開発用のdSYMなどが残らないよう、検証済みのバンドル全体で置き換える。
rm -rf "$app_bundle"
COPYFILE_DISABLE=1 ditto --norsrc --noextattr --noqtn "$staged_app" "$app_bundle"
codesign --verify --deep --strict "$app_bundle"
