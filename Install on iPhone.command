#!/bin/zsh
# Personal device install. Use Xcode's signed-in development team and a USB iPhone.
set -euo pipefail
cd "${0:A:h}"
if [[ -x /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    print -u2 "Install Xcode with iOS support and open it once to finish setup."
    print -u2 "https://apps.apple.com/us/app/xcode/id497799835"
    exit 1
fi
if ! xcodebuild -checkFirstLaunchStatus >/dev/null; then
    print -u2 "Open Xcode and finish installing its required components first."
    exit 1
fi

scratch="$(mktemp -d -t lensline-install)"
trap 'rm -rf "$scratch"' EXIT
print "Looking for your USB-connected iPhone…"
xcrun xcdevice list --timeout 6 > "$scratch/devices.json"
device="$(/usr/bin/python3 - "$scratch/devices.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as file:
    phones = [item for item in json.load(file)
              if not item.get("simulator") and item.get("interface") == "usb"
              and item.get("modelCode", "").startswith("iPhone")
              and item.get("available") and item.get("identifier")]
if len(phones) != 1:
    sys.exit("Connect one unlocked iPhone by USB, trust this Mac, and enable Developer Mode on your phone. Then try again.")
print(phones[0]["identifier"])
PY
)"
print "Building Lensline with Xcode…"
if ! xcodebuild -project Lensline.xcodeproj -scheme Lensline -configuration Debug \
    -destination "platform=iOS,id=$device" -derivedDataPath "$scratch/build" \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration -quiet build; then
    print -u2 "Check Xcode > Settings > Accounts and the Lensline target’s Signing & Capabilities team."
    exit 1
fi
app="$scratch/build/Build/Products/Debug-iphoneos/Lensline.app"
codesign --verify --strict "$app"
xcrun devicectl device install app --device "$device" "$app"
print "Lensline is installed. Open it on your iPhone and tap Start prompt after pasting your script."
