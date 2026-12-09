#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
app_name='Codex 多开管理器'
executable='CodexManager'
bundle_id="${CODEX_MANAGER_BUNDLE_ID:-local.codex.manager}"
release_version='1.1.1'
minimum_macos='14.0'
release_dir="$project_dir/dist"
source_name="$app_name-源码.zip"
disk_name="$app_name.dmg"
signing_identity="${CODEX_MANAGER_SIGNING_IDENTITY:--}"
notary_profile="${CODEX_MANAGER_NOTARY_PROFILE:-}"

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

if [[ -n "$notary_profile" && "$signing_identity" == '-' ]]; then
    fail '公证要求 Developer ID 签名，请设置 CODEX_MANAGER_SIGNING_IDENTITY。'
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/codex-manager-release.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT

cd "$project_dir"
xcrun swift test
arm_triple='arm64-apple-macosx14.0'
intel_triple='x86_64-apple-macosx14.0'
arm_scratch="$work/build-arm64"
intel_scratch="$work/build-x86_64"
xcrun swift build --scratch-path "$arm_scratch" -c release --triple "$arm_triple" --product "$executable"
arm_bin_dir="$(xcrun swift build --scratch-path "$arm_scratch" -c release --triple "$arm_triple" --show-bin-path)"
xcrun swift build --scratch-path "$intel_scratch" -c release --triple "$intel_triple" --product "$executable"
intel_bin_dir="$(xcrun swift build --scratch-path "$intel_scratch" -c release --triple "$intel_triple" --show-bin-path)"

stage="$work/disk"
app="$stage/$app_name.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources"
lipo -create "$arm_bin_dir/$executable" "$intel_bin_dir/$executable" \
    -output "$app/Contents/MacOS/$executable"
architectures="$(lipo -archs "$app/Contents/MacOS/$executable")"
[[ "$architectures" == *arm64* && "$architectures" == *x86_64* ]] || fail "通用二进制架构不完整：$architectures"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDisplayName</key><string>$app_name</string>
    <key>CFBundleExecutable</key><string>$executable</string>
    <key>CFBundleIdentifier</key><string>$bundle_id</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleIconFile</key><string>ManagerIcon.icns</string>
    <key>CFBundleName</key><string>$app_name</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$release_version</string>
    <key>CFBundleVersion</key><string>6</string>
    <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key><string>$minimum_macos</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticTermination</key><false/>
</dict>
</plist>
PLIST
plutil -lint "$app/Contents/Info.plist"

icon_source="$work/ManagerIcon.png"
swift "$project_dir/Scripts/generate-manager-icon.swift" "$project_dir/Resources/ManagerIcon.jpg" "$icon_source"
iconset="$work/ManagerIcon.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$icon_source" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$icon_source" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$resources/ManagerIcon.icns"

if [[ "$signing_identity" == '-' ]]; then
    codesign --force --sign - --timestamp=none "$app"
else
    codesign --force --sign "$signing_identity" --timestamp --options runtime "$app"
fi
codesign --verify --strict --verbose=2 "$app"
ln -s /Applications "$stage/Applications"

output="$work/output"
mkdir -p "$output"
hdiutil create -quiet -fs HFS+ -format UDZO -volname "$app_name" -srcfolder "$stage" "$output/$disk_name"
hdiutil verify -quiet "$output/$disk_name"
if [[ -n "$notary_profile" ]]; then
    xcrun notarytool submit "$output/$disk_name" --keychain-profile "$notary_profile" --wait
    xcrun stapler staple "$output/$disk_name"
    xcrun stapler validate "$output/$disk_name"
fi

source_root="$work/source/CodexManager"
mkdir -p "$source_root"
for input in README.md CHANGELOG.md Package.swift Sources Scripts Resources .github; do
    ditto --norsrc "$project_dir/$input" "$source_root/$input"
done
for input in .gitignore Package.resolved Tests LICENSE; do
    if [[ -e "$project_dir/$input" ]]; then
        ditto --norsrc "$project_dir/$input" "$source_root/$input"
    fi
done
ditto -c -k --norsrc --keepParent "$source_root" "$output/$source_name"
unzip -tq "$output/$source_name"

(
    cd "$output"
    shasum -a 256 "$disk_name" "$source_name" > SHA256SUMS.txt
    shasum -a 256 -c SHA256SUMS.txt
)
mkdir -p "$release_dir"
for file in "$disk_name" "$source_name" SHA256SUMS.txt; do
    mv -f "$output/$file" "$release_dir/$file"
done
printf '交付目录：%s\n' "$release_dir"
