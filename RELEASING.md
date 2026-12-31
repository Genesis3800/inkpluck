# Releasing Inkpluck

`Scripts/release` builds what is on `main` on GitHub, runs every check, signs the update and leaves a draft release. Nobody else sees a draft. Publishing it is the last step, and always done by a person.

## Before

1. **Number.** In `Inkpluck.xcodeproj/project.pbxproj`, set `MARKETING_VERSION` and raise `CURRENT_PROJECT_VERSION`, each in two places. An update is only offered when its build number is higher than the installed one.
2. **Notes.** Add the version at the top of `CHANGELOG.md`. People see its bullet points in the update window before they agree, so say what changes without asking them.
3. **Checks.** Run them on an unlocked Mac with the display on:

   ```sh
   Tests/run-fragment-checks.sh
   python3 -m unittest Tests/Release/test_release.py
   ```

4. **Updates.** These trials update test copies from a feed on this Mac, so a few windows open and close by themselves. The other lines start from the code of each public version, as people can update from any of them:

   ```sh
   python3 Tests/Updates/run-local.py
   python3 Tests/Updates/run-local.py --from v2.0.0 manual automatic quit-before-ready quit-ready quit-ready-save-failure
   python3 Tests/Updates/run-local.py --from v1.0.0 manual automatic quit-before-ready quit-ready quit-ready-save-failure
   ```

5. **Main.** Merge into `main` on your Mac and push. A merge made with GitHub’s button carries the e-mail address of the account.

## The draft

Both commands need the update key in the Keychain of the Mac they run on. Run them in the same checkout, as the second uploads the files that the first kept in that checkout’s build/releases. Leave out `--non-notarized` once there is a Developer ID certificate. `<version>` is the new version, as in `2.1.0`, and `<commit>` is the full commit you pushed to `main` in step 5, as `git rev-parse main` shows it.

```sh
Scripts/release <version> --non-notarized --local-only --expected-commit <commit>   # builds and signs the files, and keeps them in build/releases
Scripts/release <version> --non-notarized --expected-commit <commit>                # uploads the same files to a draft
```

- Between the two, install the app from that disk image over the previous version and try it. The first command ends by showing the second one with the commit filled in.
- If someone pushes to `main` in between, the command stops instead of building code that nobody tried. Then try the new `main` first: run both commands again with its commit.
- If a command stops half way, run it again. It carries on where it stopped.
- If the draft needs newer code, raise the build number, push, and run both commands again with `--replace-draft` and the new commit.
- Write the release’s text in the draft on GitHub.

## Publish

On GitHub, open the draft, tick **Set as the latest release** and press **Publish release**. The website’s download link and the update check use the latest release, so both offer the new version at once. If the website has to say something new, put that live at the same moment.

## After

- Download Inkpluck from the website and open it.
- Try the update in a separate macOS user account, or on another Mac, where the new version has never run, and never in the account that holds your own history. The previous version uses the same data as the new one and rewrites the list of pictures in its own older form, so 1.0.0, for example, drops pins, the app each picture came from, the keep time and the picture limit.
- There, open a copy of the previous version, copy a few texts and pictures, turn on Open at login, choose **Check for Updates…** and install the update. Then log out and in once: Inkpluck should open by itself, with everything it had, and still be allowed to see what you copy.

## When something is wrong

Open the previous release on GitHub, choose **Edit** and tick **Set as the latest release**. The website and the update check go back to it at once. Copies that already updated stay on the newer version until a higher one is released.
