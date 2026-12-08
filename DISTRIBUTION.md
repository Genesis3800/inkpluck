# Distribute Inkpluck outside the Mac App Store

Inkpluck uses Developer ID for direct downloads. Each public build needs a Developer ID Application signature and a ticket from Apple's notary service. The [local build instructions](README.md) work before enrollment. [Apple's notarization requirements](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

## Test a local release

Run these commands from the repository root.

```sh
Tests/run-fragment-checks.sh
xcodebuild -scheme Inkpluck -configuration Release -derivedDataPath build build
Scripts/check-release build/Build/Products/Release/Inkpluck.app
```

The last command verifies the built app's signature integrity, Hardened Runtime, sandbox, read-only access to user-selected files, bundle identifier, and debugger restrictions.

## Sign after enrollment

Create a **Developer ID Application** certificate for the enrolled team and install it with its private key in your Mac's keychain. Set `TEAM_ID` to your ten-character Apple Developer Team ID. Run the commands below in the same shell from the repository root. Stop if a step fails. [Create Developer ID certificates](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/)

```sh
mkdir -p build
release_dir=$(mktemp -d "$PWD/build/release.XXXXXXXX")
archive="$release_dir/Inkpluck.xcarchive"
app="$archive/Products/Applications/Inkpluck.app"
xcodebuild -scheme Inkpluck -configuration Release -destination 'generic/platform=macOS' \
  -archivePath "$archive" archive DEVELOPMENT_TEAM="${TEAM_ID:?Set TEAM_ID first}" \
  'CODE_SIGN_IDENTITY=Developer ID Application' 'OTHER_CODE_SIGN_FLAGS=$(inherited) --timestamp'
Scripts/check-release "$app" --team-id "$TEAM_ID"
```

The team check requires Apple's Developer ID Application certificate chain, the specified team, and a secure timestamp on the signed app.

## Notarize and staple

Once per signing account, run `xcrun notarytool store-credentials InkpluckNotary` and follow the prompts to save the credentials in Keychain. For each public build, submit the signed app in a ZIP and wait for Apple's result. [Apple's custom notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

```sh
Scripts/check-release "$app" --team-id "${TEAM_ID:?Set TEAM_ID first}" &&
  ditto -c -k --keepParent "$app" "$release_dir/submission.zip" &&
  xcrun notarytool submit "$release_dir/submission.zip" \
    --keychain-profile InkpluckNotary --wait --output-format json > "$release_dir/notary.json"
cat "$release_dir/notary.json"
```

Review the submission log, including any warnings. Proceed when the returned status is `Accepted`.

```sh
submission_id=$(plutil -extract id raw "$release_dir/notary.json")
xcrun notarytool log "$submission_id" --keychain-profile InkpluckNotary "$release_dir/notary-log.json"
cat "$release_dir/notary-log.json"
```

Staple the ticket to a copy of the app, then verify the app extracted from the candidate ZIP. The last command moves the verified ZIP into place.

```sh
check_dir=$(mktemp -d "$release_dir/verify.XXXXXXXX")
staged="$check_dir/staged/Inkpluck.app"
unpacked="$check_dir/unpacked/Inkpluck.app"
[ "$(plutil -extract status raw "$release_dir/notary.json")" = Accepted ] &&
  mkdir "$check_dir/staged" "$check_dir/unpacked" &&
  ditto "$app" "$staged" &&
  xcrun stapler staple "$staged" &&
  ditto -c -k --keepParent "$staged" "$check_dir/Inkpluck.zip" &&
  ditto -x -k "$check_dir/Inkpluck.zip" "$check_dir/unpacked" &&
  Scripts/check-release "$unpacked" --team-id "${TEAM_ID:?Set TEAM_ID first}" &&
  xcrun stapler validate "$unpacked" &&
  syspolicy_check distribution "$unpacked" &&
  mv "$check_dir/Inkpluck.zip" "$release_dir/Inkpluck.zip"
```

Before publishing `Inkpluck.zip`, download it through a browser on a clean, compatible Mac. Disconnect from the network, extract the ZIP with Archive Utility, open Inkpluck, and check the menu bar, clipboard consent, screenshot selection, and copy. The stapled ticket supports offline verification. [Apple's clean-Mac notarization test](https://developer.apple.com/forums/thread/130560)

For the first Developer ID release, also upgrade a local installation with sample history and an edited selection. Keep the existing bundle identifier, `local.pictexter.PicTexter`. macOS can ask for access to the existing sandbox container when the signing identity changes. Verify history, edits, settings, and launch at login after the upgrade. [Apple's sandbox container guidance](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox)
