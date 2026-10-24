#!/usr/bin/env bash
set -euo pipefail

project_root="$(cd "$(dirname "$0")/.." && pwd)"
real_home="$HOME"
scratch_dir="$project_root/.build-intel"
bundle_dir="$scratch_dir/AppMan.app"
contents_dir="$bundle_dir/Contents"
macos_dir="$contents_dir/MacOS"
resources_dir="$contents_dir/Resources"
plist_file="$contents_dir/Info.plist"
icon_file="$project_root/Resources/AppIcon/Icon.icns"
recipes_dir="$project_root/Resources/UpdateRecipes"
release_dir="$project_root/dist"
archive_file="$release_dir/AppMan-macOS-Intel-x86_64.zip"
signing_identity="AppMan Local Code Signing"
signing_keychain="$real_home/Library/Keychains/login.keychain-db"
version_file="$project_root/VERSION"
current_version="$(tr -d '[:space:]' < "$version_file" 2>/dev/null || printf '1.0.0')"
if [[ ! "$current_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "VERSION 文件格式无效（应为 x.y.z）：$current_version" >&2
  exit 1
fi
build_number="$(date +%Y%m%d%H%M%S)"
next_version="${current_version%.*}.$(( ${current_version##*.} + 1 ))"
export HOME="$scratch_dir/home"
export CLANG_MODULE_CACHE_PATH="$scratch_dir/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$scratch_dir/clang-module-cache"
mkdir -p "$HOME" "$CLANG_MODULE_CACHE_PATH"

swift build \
    --disable-sandbox \
    --configuration release \
    --arch x86_64 \
    --scratch-path "$scratch_dir"
bin_path="$(swift build \
    --disable-sandbox \
    --configuration release \
    --arch x86_64 \
    --scratch-path "$scratch_dir" \
    --show-bin-path)"

timestamp="$(date +%Y%m%d-%H%M%S)"
if [[ -d "$bundle_dir" ]]; then
    mv "$bundle_dir" "$real_home/.Trash/AppMan-Intel-build-$timestamp.app"
fi
if [[ -f "$archive_file" ]]; then
    mv "$archive_file" "$real_home/.Trash/AppMan-macOS-Intel-x86_64-$timestamp.zip"
fi

mkdir -p "$macos_dir" "$resources_dir" "$release_dir"
cp "$bin_path/AppMan" "$macos_dir/AppMan"
chmod +x "$macos_dir/AppMan"
cp "$icon_file" "$resources_dir/AppMan.icns"
if [[ -d "$recipes_dir" ]]; then
    cp -R "$recipes_dir" "$resources_dir/UpdateRecipes"
fi

cat > "$plist_file" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>AppMan</string>
    <key>CFBundleIdentifier</key>
    <string>com.dengpeng.AppMan</string>
    <key>CFBundleName</key>
    <string>AppMan</string>
    <key>CFBundleIconFile</key>
    <string>AppMan</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${current_version}</string>
    <key>CFBundleVersion</key>
    <string>${build_number}</string>
    <key>NSHumanReadableCopyright</key>
    <string>作者：Roc Deng</string>
</dict>
</plist>
PLIST

if ! security find-identity -v -p codesigning "$signing_keychain" | grep -Fq "\"$signing_identity\""; then
    echo "钥匙串中没有固定签名身份：$signing_identity" >&2
    echo "请先运行：./Scripts/setup_local_signing.sh" >&2
    exit 1
fi

codesign --force --deep --sign "$signing_identity" --keychain "$signing_keychain" --timestamp=none \
    --identifier com.dengpeng.AppMan "$bundle_dir"

codesign --verify --deep --strict "$bundle_dir"
ditto -c -k --sequesterRsrc --keepParent "$bundle_dir" "$archive_file"

printf '%s\n' "$next_version" > "$version_file"
echo "Version: $current_version (build $build_number)；下次构建：$next_version"

echo "$bundle_dir"
echo "$archive_file"
