#!/bin/zsh
set -euo pipefail
source_dir=${0:A:h}
app_dir="$HOME/Applications/Computer Use Monitor.app"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources/runtime"
xcrun swiftc -swift-version 5 -O -framework AppKit -framework ServiceManagement -lsqlite3 "$source_dir/AccessBar.swift" "$source_dir/ThreadResolver.swift" "$source_dir/StatusIcon.swift" "$source_dir/ActivityWindow.swift" "$source_dir/HistoryStore.swift" "$source_dir/ActivityDetection.swift" "$source_dir/SettingsWindow.swift" "$source_dir/ExampleScreenshots.swift" -o "$app_dir/Contents/MacOS/AccessBar"
cp "$source_dir/guard.mjs" "$source_dir/sky-service.mjs" "$source_dir/launch-cua.mjs" "$source_dir/mcp-bridge.mjs" "$app_dir/Contents/Resources/runtime/"
/usr/bin/python3 - "$app_dir/Contents/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'wb') as f:
    plistlib.dump({'CFBundleExecutable':'AccessBar','CFBundleIdentifier':'local.accessbar.computeruse',
      'CFBundleName':'Computer Use Monitor','CFBundleDisplayName':'Computer Use Monitor','CFBundlePackageType':'APPL',
      'CFBundleVersion':'3','CFBundleShortVersionString':'0.3','LSUIElement':True,
      'LSMinimumSystemVersion':'14.0','NSHighResolutionCapable':True},f)
PY
codesign --force --sign - "$app_dir"
echo "Built $app_dir"
