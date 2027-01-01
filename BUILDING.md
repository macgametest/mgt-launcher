# Building MGT Launcher

Everything is in this one project: the launcher, its Wine (ARM64 + FEX), the graphics drivers and their patches.
Every part has one build script. `paths.sh` sets all places, relative to the project folder.

## Tools
- macOS 26.5 or later on Apple silicon with Xcode (`swiftc`, `codesign`, `notarytool`, `stapler`).
- Python 3, and Homebrew tools for the Wine and driver builds (for example bison, flex, gettext, FreeType and LLVM).
  The compiler for Windows code (llvm-mingw) is downloaded.
- GStreamer's framework in `/Library/Frameworks`, for the Wine's audio and video decoders.
- A "Developer ID Application" certificate in your keychain for signed builds. Wine's loader also needs a
  provisioning profile with the cross-architecture capability for your own team (`runtime/wine/sign.sh`).

## Layout
- `app/`: the launcher. `Sources/MGTLauncher/` is the SwiftUI app, `engine/launch.py` the launch engine, `resources/`
  the game profiles, help page and entitlements, `detroit/` the shader preparation of Detroit: Become Human, `scripts/`
  the app's build.
- `runtime/`: the one Wine (patches, patch list and build), FEX, the libraries and Xodus.
- `drivers/`: one folder per graphics driver, with its build script and patches. Every patch folder has an
  `ORIGINS.md`: where each patch comes from and its licence.
- `targets/`: what can be built. `licenses/`: licence texts.

Not in git: `downloads/` (pinned downloads), `sources/` (each driver's original source; kept until a driver update
replaces it), `vendor/` (files that are not built again), `private/` (signing files and lists), `build/` (temporary),
`out/` (finished parts), `apps/` (built apps) and `scratch/` (test runs).

## Build the parts
```bash
runtime/fetch.sh
runtime/libs/build.sh
runtime/fex/build.sh
runtime/wine/build.sh
runtime/xodus/build.sh
```

Each driver has its own script, `drivers/<name>/build.sh`, and its first lines say what it needs:
- `mgt-dxmt`: first `drivers/llvm15/build.sh` and the Wine's build.
- `mtld3d`: the Wine's build and its own `fetch.sh`.
- `winemetalgl`: the Wine's source.
- `kosmickrisp` and `kosmickrisp-detroit` (MGT Detroit): first `drivers/mesa/fetch.sh`.
- `kiln` (MGT Kiln) and `mgt-orbit`, which also has `build-addon.sh` and `build-bridge.sh`.

The other driver folders are trials and debug drivers. A release doesn't include them.

## Build the app
The app build puts the finished parts of `out/` together. When `build/` is new or was emptied, run `runtime/fetch.sh`
and `runtime/libs/build.sh` first: the app build uses the unpacked Windows compiler and Vulkan's headers from there.

```bash
DEBUG=1 app/scripts/build_app.sh
```

Output: `apps/debug/MGT Launcher.app` (test hooks on, Developer ID signature, no hardened runtime). Without
`DEBUG=1` it is a release build (hardened runtime, entitlements, secure timestamp), in `apps/release/`. `MGT_APP` puts
the app somewhere else. `SIGN_IDENTITY` picks the identity (default: the first Developer ID Application certificate;
`-` signs ad-hoc). `VERSION` sets the version (numbers only, default 1.1.0) and `RELEASE_LABEL` a pre-release's
label (default `beta`, empty for a final release; the build number tells betas apart). The build number is
`app/build-number-base` plus the number of commits.

Pinned downloads for the app go to `downloads/app/`.

## Notarize
Store your notary credentials once with `xcrun notarytool store-credentials YOUR_PROFILE`, then:

```bash
NOTARY_KEYCHAIN_PROFILE=YOUR_PROFILE app/scripts/notarize.sh
```

Output: the stapled app's DMG and ZIP in `apps/release/`.

## Source archive
Every release publishes the complete source of the parts it ships, next to its disk image:

```bash
python3 -I app/scripts/make_source_archive.py
```

It reads the release app's version and writes one file per group (the launcher, the runtime, media, graphics, tools)
with `MANIFEST.txt` and `SHA256SUMS` to `apps/release/source-<version>/`. It uses only what is on this Mac
(`downloads/`, `sources/`) and never downloads; `--dry-run` lists the parts and anything missing.
