# Testing Scout without a phone

[Back to the front page](../README.md)

- `./install.sh --check` builds it for the simulator.
- `./drive.sh steps.txt` taps through the app for you, one step per line: tap, type, wait, see, shot, home, relaunch. Screenshots go to `/tmp/scout-shots/`.

The full test sends, kills and backgrounds the app mid-reply, and checks long answers. Start the pretend Mac, then run it:

```sh
SCOUT_DB=$(mktemp) python3 ScoutUITests/fake_listener.py &
xcodebuild test -project Scout.xcodeproj -scheme Scout -destination 'platform=iOS Simulator,name=iPhone 17'
```
