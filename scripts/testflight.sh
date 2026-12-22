#!/bin/zsh
# Archive Chess Duo with the stable Xcode and upload it to App Store Connect.
# Usage: scripts/testflight.sh
# Fallback only: Xcode Cloud already uploads every push to main, numbered by its own run count.
# First raise CURRENT_PROJECT_VERSION and CFBundleVersion in project.yml above the newest uploaded build.
# Needs APPLE_API_KEY (path), APPLE_API_KEY_ID and APPLE_API_ISSUER in the environment.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer   # App Store Connect rejects beta-SDK builds
OUT="${CHESSDUO_ARCHIVE_DIR:-$HOME/Library/Caches/chessduo-dd/archive}"
AUTH=(-allowProvisioningUpdates -authenticationKeyPath "${APPLE_API_KEY/#\~/$HOME}" -authenticationKeyID "$APPLE_API_KEY_ID" -authenticationKeyIssuerID "$APPLE_API_ISSUER")
mkdir -p "$OUT" "$HOME/.cache"
rm -rf "$OUT/ChessDuo.xcarchive" "$OUT/export"
xcodegen generate >/dev/null
cat > "$OUT/upload.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>app-store-connect</string>
<key>destination</key><string>upload</string>
<key>teamID</key><string>N7LRRN2YGY</string>
<key>signingStyle</key><string>automatic</string>
<key>uploadSymbols</key><true/>
<key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
# One heavy build at a time on this Mac.
lockf -k "$HOME/.cache/heavy-build.lock" nice -n 5 xcodebuild -project ChessDuo.xcodeproj -scheme ChessDuo -configuration Release \
  -destination generic/platform=iOS -archivePath "$OUT/ChessDuo.xcarchive" -derivedDataPath "$OUT/dd" \
  COMPILER_INDEX_STORE_ENABLE=NO "${AUTH[@]}" archive > "$OUT/archive.log" 2>&1 \
  || { grep "error:" "$OUT/archive.log" | sort -u | head -20; exit 1; }
xcodebuild -exportArchive -archivePath "$OUT/ChessDuo.xcarchive" -exportPath "$OUT/export" \
  -exportOptionsPlist "$OUT/upload.plist" "${AUTH[@]}" > "$OUT/upload.log" 2>&1 \
  || { grep -i "error" "$OUT/upload.log" | head -20; exit 1; }
tail -2 "$OUT/upload.log"
