<p align="center">
  <img src="Assets.xcassets/AppIcon.appiconset/Inkpluck-128@2x.png" width="128" height="128" alt="Inkpluck app icon">
</p>

# Inkpluck

Search your screenshot history by its text. Select text on an image, edit the combined preview, and copy it in selection order.

> [!NOTE]
> Requires **macOS 26 or later on Apple silicon**. Apple’s Vision and VisionKit recognize text on-device.

## Build and install

Tested with Xcode 27.2.

```sh
git clone https://github.com/Genesis3800/inkpluck.git
cd inkpluck
xcodebuild -scheme Inkpluck -configuration Release -derivedDataPath build build
```

Move `build/Build/Products/Release/Inkpluck.app` to Applications. Open Inkpluck and click the bird in the menu bar.

Update a source build with `git pull` and rebuild.
