#!/bin/zsh
set -euo pipefail
source_dir=${0:A:h}
version=${1:-0.4.0}
output=${RELEASE_OUTPUT:-"$HOME/Library/Caches/ComputerUseMonitor/releases/$version"}
app="$output/Computer Use Monitor.app"
archive="$output/Computer-Use-Monitor-macOS.zip"
: "${SIGNING_IDENTITY:?Set SIGNING_IDENTITY to a Developer ID Application identity or certificate fingerprint.}"
if [[ -z ${NOTARY_PROFILE:-} && ${ALLOW_UNNOTARIZED:-0} != 1 ]]; then
  print -u2 'Set NOTARY_PROFILE to a local notarytool Keychain profile, or explicitly set ALLOW_UNNOTARIZED=1 for a signed preview.'
  exit 1
fi
if [[ -e "$output" ]]; then
  print -u2 "Release output already exists; choose a fresh RELEASE_OUTPUT: $output"
  exit 1
fi
mkdir -p "$output"
APP_OUTPUT="$app" APP_VERSION="$version" BUILD_ARCHS='arm64 x86_64' zsh "$source_dir/build.sh"
"$app/Contents/MacOS/AccessBar" --self-test
codesign --verify --deep --strict --verbose=2 "$app"
signature=$(codesign --display --verbose=4 "$app" 2>&1)
if [[ "$signature" != *'Authority=Developer ID Application:'* ]]; then
  print -u2 'The release requires a Developer ID Application signature.'
  exit 1
fi
/usr/bin/ditto -c -k --norsrc --noextattr --noacl --keepParent "$app" "$archive"
if [[ -n ${NOTARY_PROFILE:-} ]]; then
  xcrun notarytool submit "$archive" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$output/notarization.json"
  submission=$(/usr/bin/python3 - "$output/notarization.json" <<'PY'
import json, sys
result = json.load(open(sys.argv[1]))
if result.get('status') != 'Accepted':
    raise SystemExit('Notarization was not accepted; inspect the local submission record.')
print(result['id'])
PY
)
  xcrun notarytool log "$submission" --keychain-profile "$NOTARY_PROFILE" "$output/notarization-log.json"
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  spctl --assess --type execute --verbose=2 "$app"
  # The distributed ZIP must contain the stapled app, not the submitted copy.
  rm "$archive"
  /usr/bin/ditto -c -k --norsrc --noextattr --noacl --keepParent "$app" "$archive"
  print 'Notarization accepted. Review the local notarization log for warnings before publishing.'
else
  print 'Signed preview only: Apple notarization was not performed. macOS may block the first launch.'
fi
(cd "$output" && shasum -a 256 "${archive:t}" > SHA256SUMS.txt)
print "Release archive: $archive"
print 'Only publish the ZIP and SHA256SUMS.txt; local notarization records stay private.'
