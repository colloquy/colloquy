# Colloquy

## Dependencies

This repository uses Swift packages for some of its dependencies. Xcode downloads them when you open `Colloquy.xcworkspace`. The versions in use are recorded in `Colloquy.xcworkspace/xcshareddata/swiftpm/Package.resolved`.

To update these dependencies to newer versions, use `File > Packages > Update to Latest Package Versions` in Xcode and commit the changed `Package.resolved`.

Additionally, the `Colloquy.xcworkspace` expects the bouncer repository at `../bouncer`. This dependency is not managed, so you have to place it at that location manually. If you do not have access to the bouncer repository, simply ignore the missing reference. The expected behavior is, that Colloquy for Mac builds without errors also in that case.

## Build & Run

To build and run an app, open up `Colloquy.xcworkspace` and select the appropriate scheme from the dropdown menu. For macOS builds `Colloquy (Aggregate)` is the correct target, and iOS builds should use `Colloquy (iOS)`.
