#!/bin/zsh
# Taps through Scout in the simulator: ./drive.sh steps.txt  (step syntax: see Drive in ScoutUITests.swift)
# Screenshots land in /tmp/scout-shots/drive-<name>.png. Starts the fake listener on :8091 if it isn't up.
set -e
cd ${0:A:h}
[[ -d Scout.xcodeproj ]] || { ./secrets.sh; TEAM= BUNDLE_ID=${BUNDLE_ID:-ca.zacfinkelstein.scout} xcodegen -q; }
curl -s -o /dev/null 127.0.0.1:8091/health || { SCOUT_DB=$(mktemp) python3 ScoutUITests/fake_listener.py >/tmp/scout-fake.log 2>&1 & sleep 1 }
cp ${1:?steps file} /tmp/scout-drive.txt
TEST_RUNNER_DRIVE=/tmp/scout-drive.txt xcodebuild test -project Scout.xcodeproj -scheme Scout -derivedDataPath build \
  -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:ScoutUITests/Drive/testDrive 2>&1 \
  | grep -E "error:|never saw|not on screen|still on screen|unknown step|TEST (SUCCEEDED|FAILED)|\*\* TEST" || true
