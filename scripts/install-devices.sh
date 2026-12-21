#!/bin/bash
# Builds the production (ad hoc) app and installs it on our devices.
#
#   scripts/install-devices.sh            the usual devices
#   scripts/install-devices.sh <id> ...   these devices instead
#
# The version (1.1.0) is MARKETING_VERSION in project.yml: raise it by hand
# for a change worth naming. The build number is the number of commits on the
# branch being built, so it goes up by itself and Settings > About on the
# device says exactly which commit it is running.
set -euo pipefail
cd "$(dirname "$0")/.."

DEVICES=("$@")
if [ ${#DEVICES[@]} -eq 0 ]; then
  DEVICES=(
    00008160-000A69AC0CD0000A   # iPhone Duo
    00008112-000E659E36C1A01E   # iPad Air
  )
fi

if [ -n "$(git status --porcelain -- App Packages project.yml)" ]; then
  echo "Uncommitted changes: commit first, so the build number names a commit." >&2
  exit 1
fi
BUILD=$(git rev-list --count HEAD)
VERSION=$(sed -n 's/.*MARKETING_VERSION: *"\(.*\)".*/\1/p' project.yml)

xcodegen generate >/dev/null
rm -rf build/Herdr.xcarchive build/adhoc
xcodebuild archive -scheme Herdr -configuration Release -archivePath build/Herdr.xcarchive \
  -skipPackagePluginValidation -allowProvisioningUpdates -derivedDataPath build/dd-device \
  -destination 'generic/platform=iOS' CURRENT_PROJECT_VERSION="$BUILD" 2>&1 | grep -E " error:|ARCHIVE (SUCCEEDED|FAILED)"

mkdir -p build
cat > build/ExportAdHoc.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>release-testing</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>5MNJM8N9T2</string>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath build/Herdr.xcarchive -exportPath build/adhoc \
  -exportOptionsPlist build/ExportAdHoc.plist -allowProvisioningUpdates 2>&1 | grep -E "error|EXPORT (SUCCEEDED|FAILED)"
unzip -q build/adhoc/Herdr.ipa -d build/adhoc/x

for d in "${DEVICES[@]}"; do
  out=$(xcrun devicectl device install app --device "$d" build/adhoc/x/Payload/Herdr.app 2>&1 || true)
  if [[ $out == *"App installed"* ]]; then
    seen=$(xcrun devicectl device info apps --device "$d" --bundle-id com.stoneumbrella.herdr 2>/dev/null | awk '/com.stoneumbrella.herdr/ {print $(NF-1), "(" $NF ")"}')
    echo "$d: installed, device reports $seen"
  else
    echo "$d: NOT installed: $(echo "$out" | grep -iE "error|could not" | head -1)"
  fi
done
echo "Built $VERSION ($BUILD) from $(git rev-parse --short HEAD)"
