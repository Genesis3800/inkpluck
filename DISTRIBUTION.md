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

## Prepare a release from GitHub main

Before enrollment, exercise the archive, DMG and signed-feed steps with a disposable signing key:

```sh
Scripts/release 0.8.1 --rehearse
```

The rehearsal uses a separate app identifier and local temporary files. It reads release metadata from GitHub and leaves the existing draft untouched. Use the two-build test above to exercise installation and relaunch.

After enrollment, install your Developer ID Application certificate and private key on the release Mac. Store your notary credentials once with `xcrun notarytool store-credentials InkpluckNotary`. The command selects the Mac’s valid Developer ID Application identity. If you have several, set `DEVELOPER_ID` to its fingerprint or full name, or `TEAM_ID` to select the team. Set `INKPLUCK_NOTARY_PROFILE` if you use a different Keychain profile. [Apple’s certificate guide](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/)

From the repository, run the command with your chosen three-part version:

```sh
Scripts/release 0.8.1
```

It takes a snapshot of the exact commit currently on GitHub `main`, sets the marketing version for that archive, and selects a build number at least as high as the project’s and above previous staged or published installers. It runs Inkpluck’s regression checks against the same snapshot. The command archives and exports the app, signs and checks the DMG, waits for Apple’s notarization result, staples its ticket, and verifies Gatekeeper acceptance. It then signs the feed and verifies the DMG signature and version-specific download URL. [Apple’s notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

It creates or reuses the matching GitHub draft, uploads the DMG and `appcast.xml`, and checks their SHA-256 digests against GitHub. An empty draft for the same version can be retargeted to the selected commit. A populated draft must already target that commit. After a network interruption, rerun the same command. It reuses the saved Apple submission ID and verified artifacts. The inputs, signed assets, and notary log live under `build/releases/v<version>/<commit>/<build>/`. Existing assets with different bytes stop the run for inspection.

The command stops at the **unpublished draft**. Review Apple’s log, download the draft DMG through a browser on a clean compatible Mac, and check Gatekeeper, launch, clipboard consent, screenshot selection and copy. For upgrades, verify that history and an edited preview survive relaunch. When ready, publish the draft as the latest stable release and check the public feed. GitHub’s latest-download URL works after the first stable release is published.
