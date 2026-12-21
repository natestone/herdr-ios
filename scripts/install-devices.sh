#!/bin/bash
# Builds the production (ad hoc) app and installs it on our devices.
#
#   scripts/install-devices.sh            the devices listed in Config/Devices.txt
#   scripts/install-devices.sh <id> ...   these devices instead
#
# The devices must be registered with your Apple developer team: an ad hoc
# build only installs on the devices in its provisioning profile.
#
# The version (1.1.0) is MARKETING_VERSION in project.yml: raise it by hand
# for a change worth naming. The build number is the number of commits on the
# branch being built, so it goes up by itself and Settings > About on the
# device says exactly which commit it is running.
set -euo pipefail
cd "$(dirname "$0")/.."

DEVICES=("$@")
if [ ${#DEVICES[@]} -eq 0 ]; then
  # Config/Devices.txt (yours, not in git): one device identifier per line, # for notes.
  [ -f Config/Devices.txt ] || { echo "List your devices in Config/Devices.txt (see xcrun devicectl list devices), or pass them as arguments." >&2; exit 1; }
  while read -r id _; do
    case "$id" in ""|\#*) ;; *) DEVICES+=("$id");; esac
  done < Config/Devices.txt
fi
TEAM=$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' Config/Local.xcconfig | head -1)
[ -n "$TEAM" ] || { echo "Set DEVELOPMENT_TEAM in Config/Local.xcconfig (see Config/Local.example.xcconfig)." >&2; exit 1; }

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
  <key>teamID</key><string>$TEAM</string>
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
