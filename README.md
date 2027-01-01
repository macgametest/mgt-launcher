# MGT Launcher

[macgametest.com](https://macgametest.com) · [Download](../../releases) · [YouTube](https://www.youtube.com/@MacGameTest)

MGT Launcher runs Windows games on Macs with Apple silicon. Sign in to your store, install a game and play it. Some
games run like native Mac versions, straight from the Windows copy you own.

Built on experience: more than a year of testing Windows games on Apple silicon, on the
[MacGameTest YouTube channel](https://www.youtube.com/@MacGameTest).

It's free and open source, apart from two parts by Apple that come with it. It doesn't need Rosetta.

![The library in MGT Launcher](.github/images/library.jpg)

This is the first public beta. Many games run well, some have glitches and some don't start yet. If something breaks,
please tell us.

## What you need

- A Mac with Apple silicon, M1 or later.
- macOS 26.5 or later. The app uses the latest ARM64 version of Wine, which needs macOS 26.5, and some of its graphics
  drivers need Metal 4. It's made and tested on macOS 27; on 26.5 we have only tried a few games, on a virtual Mac.
- For games that need ray tracing, such as Indiana Jones and the Great Circle, an M3 or later.
- About 4 GB for the app and its Windows setups, plus room for your games.

## Install

[![How to install MGT Launcher (video)](.github/images/install-video.jpg)](https://macgametest.com/#install)

1. Download the disk image from [Releases](../../releases) and open it.
2. Drag MGT Launcher to Applications and open it from there. It's signed and notarized by Apple; macOS asks once whether
   you want to open it.
3. Choose Continue. The app prepares Windows for your games. This takes up to 5 minutes, only once.
4. Sign in to a store, install a game and press Play.

Your settings, sign-ins, Windows setups and save backups are in `~/Library/Application Support/MGT Launcher/`. To remove
everything, delete the app and that folder. Your games stay where you installed them.

## What it can do

### Your games

- **GOG, Epic Games, Amazon Games and Xbox**, including PC Game Pass: sign in, install, play. There is no store launcher
  to install, and none running beside your game. Xbox support uses Xodus, an unofficial client.
- **The EA app, Ubisoft Connect, Battle.net and the Rockstar Games Launcher**, each in its own tab. These four are
  experimental. PC Game Pass works here too: link your accounts once, and its games from EA, Ubisoft and Blizzard install
  and play from the launcher's tab.
- **Any other Windows game**, from its `.exe` or its installer.
- **Kitten Space Agency**, straight from its maker: File › Install Kitten Space Agency… sets it up with a driver made for
  it.
- **Games you already have.** Import them from Heroic or from a folder, without downloading them again. This works for GOG,
  Epic and Amazon games, and for Xbox games that MGT Launcher downloaded. A copy from the Xbox app on a Windows PC can't be
  used.

| Xbox and PC Game Pass | Ubisoft Connect |
|---|---|
| ![Install from Xbox](.github/images/xbox.jpg) | ![The Ubisoft Connect tab](.github/images/launcher-tab.jpg) |

### Setting up a game

- **Profiles.** Some games have a profile that sets everything when you add them: the graphics driver, the translator, the
  kind of PC the game sees, and what else it needs.
- **Automatic graphics.** For every other game the app picks a driver, and you can change it.
- **Analyze** looks at a game's files and suggests settings. Nothing changes until you accept it. It also finds the profile
  of a game you installed in a store launcher.
- **Windows PC.** Choose what the game thinks it runs on: the graphics card, its memory and more. Some games switch
  features on or off by that.
- **DLSS** runs through Apple's MetalFX. Ray tracing works in supported games on M3 and newer, and HDR on displays that
  have it.
- **Upscaling with MetalFX**, for games without DLSS: set a lower resolution, and the picture is scaled up to your screen.
- **Frame limit**, for smoother, steadier gameplay.
- **Test Run** starts a game with settings you haven't saved. It can use a virtual monitor: the game sees only that screen
  and opens in a window you can move. Handy for games that have trouble with full screen or resolutions.
- **More than one monitor.** Choose which one a game opens on. Experimental.
- **Variables**, for those who know what they want.

![A game's settings](.github/images/game-settings.jpg)

### Around the games

- **Shared Wine setups.** Games share one Windows setup, so the same Windows parts aren't installed again and again. Each
  game keeps its own settings, any game can have a setup of its own, and the store launchers have theirs.
- **Shader caches** in one window: which game and driver they belong to, how big they are, and a way to remove them.
- **A native Mac app**, written in Swift and built for speed. Six colour themes, light or dark.

### Your accounts

You sign in on each store's own page, and MGT Launcher never saves your password. It keeps only the sign-in token, in a
file that only your Mac user can read. The file isn't encrypted by the app; FileVault protects it if you use it. Tokens are
left out when you export the launcher's data. GOG, Epic and Amazon use the same open-source tools as Heroic (gogdl,
Legendary and nile), and Xbox uses Xodus. The EA app, Ubisoft Connect, Battle.net and Rockstar are the companies' own
programs, with their own sign-in.

## The harder games

Microsoft Flight Simulator 2020 and 2024, ARC Raiders, THE FINALS, Indiana Jones and the Great Circle and DOOM: The Dark
Ages run on an M5 Pro. They are experimental: they took work, and a game update can break or improve them.

ARC Raiders and THE FINALS use anti-cheat, and their makers don't support playing on a Mac. Play them at your own risk.

What each game needs, and what to expect from it, is in [GAMES.md](GAMES.md).

## What to expect

- Most online games with kernel-level anti-cheat don't work.
- Steam isn't supported.
- The first start of a game can take a few minutes while its graphics are prepared, and it can look frozen meanwhile.
- Games are translated as they run, so don't expect the speed of a Windows PC with similar hardware.
- No store or game maker officially supports playing this way. It's your account and your choice.

## How it works

Wine does the Windows part. Ours is version 12.0-rc3, built as a native ARM program, with about 200 patches of our own
and from other projects. The game's x86 code, AVX included, is translated by FEX or, for 64-bit games, by Apple's
CrossArchitecture; if a game has trouble with one, try the other. Rosetta isn't used.

Drawing goes through a driver that turns the game's graphics into Metal. No single one is best for everything, so there
are several, and "Automatic" picks one for you:

| Driver | For | Based on |
|---|---|---|
| D3DMetal 4.0 beta 4 | 64-bit DirectX 11 and 12 games, with Metal 4 | Apple's Game Porting Toolkit |
| MGT DXMT 3.1.1.23 | DirectX 10, 11 and 12, also 32-bit games | DXMT and Alloy |
| MTLd3D 0.21.0 | DirectX 8 and 9, mostly 32-bit games | |
| WineMetalGL 4.8.1 | OpenGL | |
| MGT Kiln 1.86 | id Tech games on Vulkan, with ray tracing, MetalFX, HDR and frame generation | Evolved from DOOM Eternal Recomp's renderer |
| KosmicKrisp | Vulkan | Mesa 26.3.3 |
| MGT Detroit | Detroit: Become Human | KosmicKrisp, Mesa 26.3.1 |
| MGT Orbit 1.1 | Kitten Space Agency | MGT Kiln and the game's Mac port |

The app itself is written in Swift, with a Python script that sets up Windows and starts the games. Everything is in this
repository: the app in `app/`, Wine and FEX in `runtime/`, the graphics drivers in `drivers/`. To build it yourself, see
[BUILDING.md](BUILDING.md).

## When something goes wrong

Choose Help › Report a Problem… It puts the logs into one file you can send to contact@macgametest.com. Please say which
Mac and which macOS version you have.

## No games included

MGT Launcher comes with no games, and no artwork, shaders or program code from any game. Game names, covers and logos
belong to their owners. The app loads covers from online stores and game databases; the ones in the pictures on this page
are only there to show the app, and aren't covered by its licence.

MGT Launcher is not affiliated with Apple, Microsoft, GOG, Epic Games, Amazon, Ubisoft, Rockstar Games, Electronic Arts,
Blizzard Entertainment or any game publisher.

## Credits

This project stands on a lot of other people's work: Wine, FEX, Apple's D3DMetal and CrossArchitecture, DXMT and its Alloy
fork, DOOM Eternal Recomp, the Mac port of Kitten Space Agency, WineMetalGL, MTLd3D, Mesa's KosmicKrisp, GStreamer (with
MoltenVK), Wine Mono, Wine Gecko, Legendary, nile and Xodus, and patches from MetalSharp, Highball, athei and
MetalHorizon. Thank you to everyone behind them.

The full list, with versions and licences, is in [NOTICES.txt](NOTICES.txt) and
[licenses/SOURCES.txt](licenses/SOURCES.txt), and in the app under Settings › About › Credits & Licenses.

## Licence and source

MGT Launcher is free software under the [GNU General Public License, version 3 or later](LICENSE). The parts it includes
keep their own licences.

D3DMetal and CrossArchitecture are not open source. They are Apple's files, unchanged, under Apple's licence, which allows
use for developing, testing and evaluating games and passing them on for non-commercial purposes only. If you share MGT
Launcher, that applies to you too. Apple doesn't support or endorse this project. The app also works without them, with
MGT DXMT and FEX.

The repository holds our code, patches and build scripts; each patch folder has an `ORIGINS.md` that says where its patches
come from. Every release also has an archive with the complete source of the GPL and LGPL parts, as built, with our
changes.
