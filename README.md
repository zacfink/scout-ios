<img src="docs/app.png" width="250" align="right" alt="Scout answering the question What's due this week?">

# Scout for iPhone

**Beta:** most features are in. If you find a bug, open an issue.

Hold the button and ask. Claude, on your Mac at home, answers out loud on your phone.

- It knows what's in your notes.
- Keep asking, and it follows along.
- Can't talk? Type instead.
- Anything that sends or changes something waits until you tap **Do it**.

## Install

1. Set up [Scout for Mac](https://github.com/zacfink/scout-mac) first.
2. Get Xcode and `brew install xcodegen`. Your iPhone needs iOS 27, and Tailscale signed in to the same account.
3. Plug in your iPhone and run this:

```sh
git clone https://github.com/zacfink/scout-ios.git && cd scout-ios
./install.sh
```

A free Apple account works. The app then lasts 7 days, and running it again renews it.

[Testing it without a phone](docs/details.md) · [MIT licensed](LICENSE)

<br clear="right">
