#!/usr/bin/env bash
set -euo pipefail

project_root="$(cd "$(dirname "$0")/.." && pwd)"
bundle_dir="$project_root/.build/AppMan.app"
scratch_dir="$project_root/.build/app-bundle-swiftpm"
contents_dir="$bundle_dir/Contents"
macos_dir="$contents_dir/MacOS"
resources_dir="$contents_dir/Resources"
plist_file="$contents_dir/Info.plist"
icon_file="$project_root/Resources/AppIcon/Icon.icns"
recipes_dir="$project_root/Resources/UpdateRecipes"
sdk_path="$(xcrun --sdk macosx --show-sdk-path)"
signing_identity="AppMan Local Code Signing"
signing_keychain="$HOME/Library/Keychains/login.keychain-db"

timestamp="$(date +%Y%m%d-%H%M%S)"
mkdir -p "$scratch_dir/clang-module-cache" "$scratch_dir/swiftpm-module-cache"
CLANG_MODULE_CACHE_PATH="$scratch_dir/clang-module-cache" \
SWIFTPM_MODULECACHE_OVERRIDE="$scratch_dir/swiftpm-module-cache" \
xcrun swift build \
  --disable-sandbox \
  --configuration release \
  --build-system native \
  --sdk "$sdk_path" \
  --scratch-path "$scratch_dir"
bin_path="$(
  CLANG_MODULE_CACHE_PATH="$scratch_dir/clang-module-cache" \
  SWIFTPM_MODULECACHE_OVERRIDE="$scratch_dir/swiftpm-module-cache" \
  xcrun swift build \
    --disable-sandbox \
    --configuration release \
    --build-system native \
    --sdk "$sdk_path" \
    --scratch-path "$scratch_dir" \
    --show-bin-path
)"

if [[ -e "$bundle_dir" ]]; then
  mv "$bundle_dir" "$HOME/.Trash/AppMan-build-$timestamp.app"
fi
mkdir -p "$macos_dir" "$resources_dir"

cp "$bin_path/AppMan" "$macos_dir/AppMan"
chmod +x "$macos_dir/AppMan"
cp "$icon_file" "$resources_dir/AppMan.icns"
if [[ -d "$recipes_dir" ]]; then
  cp -R "$recipes_dir" "$resources_dir/UpdateRecipes"
fi

cat > "$plist_file" <<'PLIST'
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
    <string>0.1</string>
    <key>CFBundleVersion</key>
    <string>1</string>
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
codesign --verify --deep --strict --verbose=2 "$bundle_dir"

echo "$bundle_dir"
