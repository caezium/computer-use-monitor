#!/bin/zsh
set -euo pipefail
source_dir=${0:A:h}
app_dir=${APP_OUTPUT:-"$HOME/Applications/Computer Use Monitor.app"}
app_version=${APP_VERSION:-0.4.0}
app_build=${APP_BUILD:-4}
architecture_list=${BUILD_ARCHS:-$(uname -m)}
architectures=(${=architecture_list})
build_dir=$(mktemp -d "${TMPDIR:-/tmp/}computer-use-monitor-build.XXXXXX")
trap 'rm -rf "$build_dir"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
sources=(AccessBar.swift ThreadResolver.swift StatusIcon.swift ActivityWindow.swift HistoryStore.swift ActivityDetection.swift SettingsWindow.swift ExampleScreenshots.swift DeviceTransport.swift PairedDevices.swift)
binaries=()
cd "$source_dir"
for architecture in "${architectures[@]}"; do
  case "$architecture" in arm64|x86_64) ;; *) print -u2 "Unsupported architecture: $architecture"; exit 1 ;; esac
  binary="$build_dir/AccessBar-$architecture"
  xcrun swiftc -swift-version 5 -O -gnone -module-name ComputerUseMonitor \
    -target "$architecture-apple-macosx14.0" -sdk "$sdk" \
    -file-prefix-map "$source_dir=." -file-compilation-dir . \
    -framework AppKit -framework ServiceManagement -lsqlite3 "${sources[@]}" -o "$binary"
  binaries+=("$binary")
done
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources/runtime"
xcrun lipo -create "${binaries[@]}" -output "$app_dir/Contents/MacOS/AccessBar"
xcrun strip -S "$app_dir/Contents/MacOS/AccessBar"
cp "$source_dir/guard.mjs" "$source_dir/sky-service.mjs" "$source_dir/launch-cua.mjs" "$source_dir/mcp-bridge.mjs" "$app_dir/Contents/Resources/runtime/"
/usr/bin/python3 - "$app_dir/Contents/Info.plist" "$app_version" "$app_build" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'wb') as f:
    plistlib.dump({'CFBundleExecutable':'AccessBar','CFBundleIdentifier':'local.accessbar.computeruse',
      'CFBundleName':'Computer Use Monitor','CFBundleDisplayName':'Computer Use Monitor','CFBundlePackageType':'APPL',
      'CFBundleVersion':sys.argv[3],'CFBundleShortVersionString':sys.argv[2],'LSUIElement':True,
      'LSMinimumSystemVersion':'14.0','NSHighResolutionCapable':True,
      'NSLocalNetworkUsageDescription':'Pair with Computer Use Monitor on your other Macs to check and control computer-use access.'},f)
PY
xattr -cr "$app_dir"
if [[ -n ${SIGNING_IDENTITY:-} ]]; then
  codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$app_dir"
else
  codesign --force --sign - "$app_dir"
fi
echo "Built $app_dir"
