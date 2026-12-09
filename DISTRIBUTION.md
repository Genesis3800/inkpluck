# Distribute Inkpluck outside the Mac App Store

GitHub Releases hosts Inkpluck’s signed Sparkle feed and versioned DMGs. Direct-download builds check `https://github.com/Genesis3800/inkpluck/releases/latest/download/appcast.xml`. Each published stable release must include that filename. Ordinary builds from a clone use local-only settings. [GitHub release links](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases) · [Sparkle’s distribution guide](https://sparkle-project.org/documentation/publishing/)

## Before enrollment

Run these commands from the repository root to verify a local build.

```sh
Tests/run-fragment-checks.sh
xcodebuild -scheme Inkpluck -configuration Release -derivedDataPath build build
Scripts/check-release build/Build/Products/Release/Inkpluck.app
```

Run `python3 Tests/Updates/run-local.py` to exercise an actual DMG update before publishing. It creates two disposable builds, a private clipboard and history, and a loopback feed signed with a temporary key. The checks cover manual and scheduled discovery, relaunch with an edited preview, retry after an outage, a withdrawn release, and a damaged download.

A locally signed build works for development. Gatekeeper can block a downloaded copy. Plan the public launch after obtaining a Developer ID Application certificate and notarizing the download. Sparkle is free to use under its MIT license. Its notices ship inside Inkpluck. [Apple’s Developer ID overview](https://developer.apple.com/developer-id/) · [Sparkle license](https://github.com/sparkle-project/Sparkle/blob/2.10.1/LICENSE)

## Release identity

The release feed URL and public verification key are in [GitHubRelease.xcconfig](Configuration/GitHubRelease.xcconfig). The permanent private signing key lives in the release Mac’s login Keychain under the Sparkle account `Inkpluck`. To verify that this Mac holds the matching key, run these commands from the repository root in the same shell.

```sh
packages="$PWD/build/SourcePackages"
xcodebuild -resolvePackageDependencies -scheme Inkpluck -clonedSourcePackagesDirPath "$packages"
sparkle_bin="$packages/artifacts/sparkle/Sparkle/bin"
public_key=$("$sparkle_bin/generate_keys" --account Inkpluck -p)
test "$public_key" = "$(awk '$1 == "INKPLUCK_UPDATE_PUBLIC_KEY" { print $3 }' Configuration/GitHubRelease.xcconfig)"
```

To make a recovery copy, mount an encrypted volume you control. Export the private key directly to a new file on that volume with `"$sparkle_bin/generate_keys" --account Inkpluck -x "/Volumes/Inkpluck Recovery/inkpluck-sparkle.key"`, substituting the actual mounted volume name. Eject the volume and keep the encrypted copy off this Mac with its password stored separately. On a replacement Mac, use `-f` with the recovery file to import it, then repeat the public-key check above. [Sparkle key management](https://sparkle-project.org/documentation/#eddsa-ed25519-signatures)

After Apple enrollment, install your team’s Developer ID Application certificate and private key in Keychain. Set `TEAM_ID` to your ten-character Apple team ID and `DEVELOPER_ID` to the certificate’s signing identity. Run `xcrun notarytool store-credentials InkpluckNotary` and follow its prompts. [Apple’s certificate instructions](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/)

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
  -xcconfig Configuration/GitHubRelease.xcconfig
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

## Stage the DMG and feed in a GitHub draft

Use a draft tagged `v<marketing version>` targeting the exact commit used for the archive. The first draft uses `v0.8.1`. For subsequent releases, create the matching draft in GitHub. Generate a single-release feed in a fresh directory so that each download URL points to a specific tag. If adding release notes, put an HTML file next to the staged DMG with the same basename before generating the feed. [Sparkle’s publishing guide](https://sparkle-project.org/documentation/publishing/)

```sh
repo=Genesis3800/inkpluck
tag="v$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
channel=$(mktemp -d "$release_dir/channel.XXXXXXXX")
download_url="https://github.com/$repo/releases/download/$tag/"
test "$(gh release view "$tag" --repo "$repo" --json isDraft --jq .isDraft)" = true &&
  test "$(plutil -extract SUPublicEDKey raw "$app/Contents/Info.plist")" = "${public_key:?Verify the release key first}" &&
  test "$(plutil -extract SUFeedURL raw "$app/Contents/Info.plist")" = "https://github.com/$repo/releases/latest/download/appcast.xml" &&
  Scripts/check-release "$app" --team-id "${TEAM_ID:?Set TEAM_ID}" &&
  xcrun stapler validate "$dmg" &&
  cp "$dmg" "$channel/" &&
  "$sparkle_bin/generate_appcast" --account Inkpluck --maximum-deltas 0 --embed-release-notes \
    --download-url-prefix "$download_url" -o "$channel/appcast.xml" "$channel" &&
  "$sparkle_bin/sign_update" --account Inkpluck --verify "$channel/appcast.xml" &&
  test "$(xmllint --xpath 'string(/rss/channel/item/enclosure/@url)' "$channel/appcast.xml")" = "$download_url$(basename "$dmg")" &&
  gh release upload "$tag" "$channel/$(basename "$dmg")" "$channel/appcast.xml" --repo "$repo"
```

Inspect the draft and both assets with `gh release view "$tag" --repo "$repo" --json isDraft,targetCommitish,assets`. Compare the uploaded SHA-256 digests with `shasum -a 256 "$channel/$(basename "$dmg")" "$channel/appcast.xml"`. If an upload was interrupted, verify the existing asset and upload the missing one from the same directory.

When approving the public launch, publish the verified draft as the latest stable release. Confirm the stable feed URL serves the same signed bytes before announcing it. Until the first stable release is published, GitHub’s public latest-download link returns 404. [GitHub release behavior](https://docs.github.com/en/repositories/releasing-projects-on-github/about-releases)

Before announcing the release, exercise **Check for Updates…** on both the previous and current public builds. From the older build, install through the circled arrow and verify the version, ordered selections, edited Copy Preview, and clipboard after relaunch.
