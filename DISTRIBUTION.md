# Distribute Inkpluck outside the Mac App Store

The website download and the Sparkle update can use the same versioned DMG. Inkpluck discovers releases from a signed XML feed at a stable HTTPS URL. The source repository can stay public. By default, builds made from a clone have no update channel. [Sparkle’s distribution guide](https://sparkle-project.org/documentation/publishing/)

## Before enrollment

Run these commands from the repository root to verify a local build.

```sh
Tests/run-fragment-checks.sh
xcodebuild -scheme Inkpluck -configuration Release -derivedDataPath build build
Scripts/check-release build/Build/Products/Release/Inkpluck.app
```

Run `python3 Tests/Updates/run-local.py` to exercise an actual DMG update before publishing. It creates two disposable builds, a private clipboard and history, and a loopback feed signed with a temporary key. The checks cover manual and scheduled discovery, relaunch with an edited preview, retry after an outage, a withdrawn release, and a damaged download.

A locally signed build works for development. Gatekeeper can block a downloaded copy. Plan the public launch after obtaining a Developer ID Application certificate and notarizing the download. Sparkle is free to use under its MIT license. Its notices ship inside Inkpluck. [Apple’s Developer ID overview](https://developer.apple.com/developer-id/) · [Sparkle license](https://github.com/sparkle-project/Sparkle/blob/2.10.1/LICENSE)

## Set up the release channel once

1. Choose the permanent HTTPS feed URL and a directory for immutable downloads. The website can host both, or the downloads can use a separate host. Set `FEED_URL` to the full URL ending in `appcast.xml` and `DOWNLOAD_URL` to the public download directory, including the trailing slash.
2. Install your team’s Developer ID Application certificate and private key in Keychain. Set `TEAM_ID` to your team’s ten-character ID and `DEVELOPER_ID` to the certificate’s signing identity. Run `xcrun notarytool store-credentials InkpluckNotary` and follow its prompts. [Apple’s certificate instructions](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/)
3. Resolve the pinned Sparkle package. Generate Inkpluck’s Ed25519 signing key under a dedicated Keychain account. Make an encrypted backup of the private key outside the repository. The archive needs only its public half. [Sparkle key management](https://sparkle-project.org/documentation/#eddsa-ed25519-signatures)

```sh
packages="$PWD/build/SourcePackages"
xcodebuild -resolvePackageDependencies -scheme Inkpluck -clonedSourcePackagesDirPath "$packages"
sparkle_bin="$packages/artifacts/sparkle/Sparkle/bin"
"$sparkle_bin/generate_keys" --account Inkpluck
public_key=$("$sparkle_bin/generate_keys" --account Inkpluck -p)
```

On later releases, reuse the same feed URL and Keychain account. The app contains the public verification key, so replacing the private key requires a planned rotation.

## Archive, export, and package

Set the marketing version and increment `CURRENT_PROJECT_VERSION` for each public build. Use the same bundle identifier, `local.pictexter.PicTexter`, to preserve the existing history container. Run the following in the same shell with the variables above set, and stop on any failure. The Developer ID **export** re-signs Sparkle’s helpers along with Inkpluck. [Sparkle’s signing instructions](https://sparkle-project.org/documentation/sandboxing/#code-signing)

```sh
mkdir -p build
release_dir=$(mktemp -d "$PWD/build/release.XXXXXXXX")
archive="$release_dir/Inkpluck.xcarchive"
xcodebuild -scheme Inkpluck -configuration Release -destination 'generic/platform=macOS' \
  -archivePath "$archive" -clonedSourcePackagesDirPath "$packages" archive \
  DEVELOPMENT_TEAM="${TEAM_ID:?Set TEAM_ID}" CODE_SIGN_IDENTITY="${DEVELOPER_ID:?Set DEVELOPER_ID}" \
  'OTHER_CODE_SIGN_FLAGS=$(inherited) --timestamp' \
  INKPLUCK_DISTRIBUTION=INKPLUCK_DIRECT_DOWNLOAD \
  INKPLUCK_UPDATE_FEED_URL="${FEED_URL:?Set FEED_URL}" \
  INKPLUCK_UPDATE_PUBLIC_KEY="${public_key:?Read the public key from Keychain}"
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$release_dir/export" \
  -exportOptionsPlist Configuration/DeveloperIDExport.plist

app="$release_dir/export/Inkpluck.app"
build_number=$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")
dmg="$release_dir/Inkpluck-$build_number.dmg"
Scripts/package-dmg "$app" "$dmg" "$TEAM_ID" "$DEVELOPER_ID"
```

The packaging script verifies the exported app, its sandbox, updater settings, and the Developer ID signatures of its embedded Sparkle helpers. It makes a read-only DMG with an Applications shortcut. [Apple’s Mac packaging guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)

## Notarize, staple, and test the DMG

Submit the signed outer disk image. The notary service processes its nested code. Save the submission log and review any warnings. [Apple’s notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

```sh
xcrun notarytool submit "$dmg" --keychain-profile InkpluckNotary \
  --wait --output-format json > "$release_dir/notary.json"
submission_id=$(plutil -extract id raw "$release_dir/notary.json")
xcrun notarytool log "$submission_id" --keychain-profile InkpluckNotary "$release_dir/notary-log.json"
cat "$release_dir/notary-log.json"
[ "$(plutil -extract status raw "$release_dir/notary.json")" = Accepted ] &&
  xcrun stapler staple "$dmg" &&
  xcrun stapler validate "$dmg" &&
  spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
```

On a clean compatible Mac, download the candidate DMG in a browser, disconnect, open it, drag Inkpluck to Applications, and launch it. Check clipboard consent, history, selection, copy, and launch at login. In a separate upgrade test, use an installation with sample history, selections, and an edited Copy Preview. macOS can ask permission to reuse an existing sandbox container when its signing identity changes. [Apple’s clean-Mac test](https://developer.apple.com/forums/thread/130560) · [Sandbox container guidance](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox)

## Publish the signed feed

Generate the feed from the **final stapled bytes**, including for the first public release. Keep a local staging directory containing only public release DMGs and the previous feed. Versioned filenames let older feed entries keep pointing at their original artifacts. If adding release notes, put an HTML file next to its DMG with the same basename. This command embeds the notes inside the signed feed. [Sparkle’s publishing guide](https://sparkle-project.org/documentation/publishing/)

```sh
channel="$PWD/build/public-channel"
mkdir -p "$channel"
xcrun stapler validate "$dmg" &&
  cp -n "$dmg" "$channel/" &&
  cmp "$dmg" "$channel/$(basename "$dmg")" &&
  "$sparkle_bin/generate_appcast" --account Inkpluck --maximum-deltas 0 --embed-release-notes \
    --download-url-prefix "${DOWNLOAD_URL:?Set DOWNLOAD_URL}" -o "$channel/appcast.xml" "$channel"
```

Upload the DMG first. Confirm its public URL serves the exact file. Then publish `appcast.xml` unchanged at `FEED_URL`, with cache revalidation enabled. Point the website’s download button to the DMG. Sparkle verifies both the feed and the update archive. If edits to either are necessary, regenerate the signatures before publishing.

Before announcing the release, exercise **Check for Updates…** on both the previous and current public builds. From the older build, install through the circled arrow and verify the version, ordered selections, edited Copy Preview, and clipboard after relaunch.
