# Notifier maintenance

`notifier.swift` is the reviewable source for the notification app.
`notify.sh` summarizes only the output from the current autoupdate run and
passes the resulting title, subtitle, and message to the app as arguments.
The native helper uses macOS's UserNotifications framework and runs as a
background UI app, so it does not appear in the Dock.

## Validate without signing

```sh
bash -n notifier/notify.sh
bash -n notifier/build.sh
swift build
ruby test/notifier_test.rb
```

The package manifest also allows CodeQL to compile and analyze the standalone
Swift source. CI performs these checks but does not sign or replace the
committed app.

## Rebuild and sign locally

Set the identity exactly as shown by `security find-identity -v -p codesigning`:

```sh
CODESIGN_IDENTITY="Developer ID Application: Example (TEAMID)" notifier/build.sh
```

The app version is read from the repository's `VERSION` file, which is also
used by `brew autoupdate --version`.

The build happens in a temporary directory. The committed app is replaced only
after signing and strict verification succeed.

## Notarize a release

Run these commands from the tap root after building with a Developer ID
Application certificate. If you need a Keychain profile, create one once
using the interactive prompts in Terminal:

```sh
xcrun notarytool store-credentials "homebrew-autoupdate"
```

Check the version and signature, then submit a ZIP containing only the app:

```sh
app="$PWD/notifier/brew-autoupdate.app"
archive="$(mktemp -d)/brew-autoupdate-$(cat VERSION).zip"
ruby test/notifier_test.rb &&
  ditto -c -k --keepParent "$app" "$archive" &&
  xcrun notarytool submit "$archive" --keychain-profile "homebrew-autoupdate" --wait
```

Keep the submission ID. If Apple rejects the submission, inspect the log with
`xcrun notarytool log <submission-id> --keychain-profile "homebrew-autoupdate"`.
Once Apple reports `Accepted`, staple the ticket to the same app and verify it:

```sh
xcrun stapler staple "$app" &&
  xcrun stapler validate "$app" &&
  codesign --verify --deep --strict --all-architectures --verbose=2 "$app" &&
  spctl --assess --type execute --verbose=4 "$app"
```

Expect `source=Notarized Developer ID`. Include the entire stapled app in the
release commit, including any new ticket file. Leave the ZIP outside Git.
If you rebuild or re-sign the app, repeat the notarization process.

Test notification permission separately on a Mac running the affected macOS
version. Run the executable directly, just as `notify.sh` does:

```sh
"$app/Contents/MacOS/brew-autoupdate-notifier" "Homebrew autoupdate" "$(cat VERSION)" "Notification test"
```

On a fresh account, allow notifications when prompted. Confirm the notification
appears and that a scheduled run with notifications enabled also delivers one.
