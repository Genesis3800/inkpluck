<p align="center">
  <img src="Assets.xcassets/AppIcon.appiconset/Inkpluck-128@2x.png" width="128" height="128" alt="Inkpluck app icon">
</p>

# Inkpluck

Everything you copy, in one small window: text, links, colours, files and pictures. Press ⇧⌘C, then click text, a link, a colour or a file to copy it again, or type to search. Click a picture to open it.

Inkpluck also reads the text in your screenshots. Select words in any order, join wrapped lines into paragraphs, copy selected cells into a spreadsheet, or copy and open links. Point at a copied PDF to read it the same way, page by page. Everything stays on your Mac, and you can pause saving or leave apps out.

> [!NOTE]
> Requires **macOS 26 or later on Apple silicon**.

## Build and install

Tested with Xcode 27.3.

```sh
git clone https://github.com/Genesis3800/inkpluck.git
cd inkpluck
xcodebuild -scheme Inkpluck -configuration Release -derivedDataPath build build
```

Move `build/Build/Products/Release/Inkpluck.app` to Applications. Open Inkpluck and click the bird in the menu bar.

Update a source build with `git pull` and rebuild.
