#!/bin/zsh
# Puts Scout on your iPhone. Plug it in, unlock it, then run ./install.sh. Works with a free Apple account.
# It works out the rest. To choose yourself: TEAM=ABCDE12345 BUNDLE_ID=com.you.scout PHONE=<device id> ./install.sh   (or put them in local.env)
# ./install.sh --check only builds it for the simulator.
set -e; cd ${0:A:h}; [[ -f local.env ]] && source ./local.env
stop() { print -r -- "$1"; exit 1; }
xcodebuild -version >/dev/null 2>&1 || stop "You need Xcode, free on the App Store. Open it once, then run this again."
command -v xcodegen >/dev/null || stop "You need XcodeGen. With Homebrew: brew install xcodegen"
export BUNDLE_ID=${BUNDLE_ID:-com.$(id -un | tr -cd 'a-zA-Z0-9').scout} TEAM
if [[ $1 != --check ]]; then
  [[ -n $TEAM ]] || TEAM=$(security find-certificate -c "Apple Development" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | sed -nE 's/.*OU ?= ?([A-Z0-9]{10}).*/\1/p')
  [[ -n $TEAM ]] || stop "Add your Apple account first: Xcode › Settings › Apple Accounts. Then select it, press Manage Certificates, and add Apple Development."
  if [[ -z $PHONE ]]; then
    j=$(mktemp); xcrun devicectl list devices -j $j >/dev/null 2>&1 || true
    PHONE=$(python3 - $j "iPhone" <<'P'
import json, sys
try: ds = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception: ds = []
ds = [d for d in ds if d["hardwareProperties"].get("deviceType") == sys.argv[2] and d["connectionProperties"].get("tunnelState") != "unavailable"]
print(ds[0]["hardwareProperties"]["udid"] if ds else "")
P
)
  fi
  [[ -n $PHONE ]] || stop "No iPhone found. Plug it in, unlock it and tap Trust. If it's new to this, turn on Developer Mode: Settings › Privacy & Security."
fi
# where your Mac is, and the token it checks (both made by scout-mac/install.sh)
if [[ $1 == --check ]]; then ./secrets.sh; else
  [[ -s ~/.config/scout/claude-token ]] || stop "Set up the Mac first: https://github.com/zacfink/scout-mac"
  ts=$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale); ip=$($ts ip -4 2>/dev/null | head -1)
  [[ -n $ip ]] || stop "Tailscale is not running on this Mac. Open it, then run this again."
  ./secrets.sh "$(cat ~/.config/scout/claude-token)" "http://$ip:8090"
fi
xcodegen generate -q
if [[ $1 == --check ]]; then
  xcodebuild -project Scout.xcodeproj -scheme Scout -destination 'generic/platform=iOS Simulator' -derivedDataPath build -quiet build CODE_SIGNING_ALLOWED=NO; echo "It builds."; exit
fi
echo "Building Scout…"
xcodebuild -project Scout.xcodeproj -scheme Scout -configuration Release -destination "id=$PHONE" -derivedDataPath build -allowProvisioningUpdates -allowProvisioningDeviceRegistration -quiet build
xcrun devicectl device install app --device $PHONE build/Build/Products/Release-iphoneos/Scout.app >/dev/null
xcrun devicectl device process launch --device $PHONE $BUNDLE_ID >/dev/null 2>&1 && echo "Done. Scout is open on your iPhone." || echo "Installed. If it won't open: Settings › General › VPN & Device Management, tap your account and Trust."
echo "With a free Apple account it stops opening after 7 days. Run this again to renew it."
