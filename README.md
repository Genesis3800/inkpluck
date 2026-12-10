<p align="center">
  <img src="Assets.xcassets/AppIcon.appiconset/Inkpluck-128@2x.png" width="128" height="128" alt="Inkpluck app icon">
</p>

# Inkpluck

Search screenshots by their text. Select and edit text in any order, join wrapped lines into paragraphs, copy selected cells into a spreadsheet, or copy and open links. Recognition runs on your Mac.

> [!NOTE]
> Requires **macOS 26 or later on Apple silicon**.

## Build and install

Tested with Xcode 27.2.

```sh
git clone https://github.com/Genesis3800/inkpluck.git
cd inkpluck
xcodebuild -scheme Inkpluck -configuration Release -derivedDataPath build build
```

Move `build/Build/Products/Release/Inkpluck.app` to Applications. Open Inkpluck and click the bird in the menu bar.

Update a source build with `git pull` and rebuild.
