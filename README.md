<div align="center">

<img src=".github/images/icon.png" width="112" alt="">

# MGT Launcher

**Windows games on your Apple silicon Mac**

[Website](https://macgametest.com) · [Download](../../releases) · [Tested games](https://macgametest.com/games) · [Launch video](https://youtu.be/38du5EW04lo) · [YouTube](https://www.youtube.com/@MacGameTest)

![The MGT Launcher library](.github/images/library.jpg)

</div>

**Latest version: 1.1 beta build 1040**

## Requirements

- Apple silicon, M1 or later. Ray tracing needs M3 or later.
- macOS 26.5 or later. Made and tested on macOS 27.
- About 4 GB, plus room for your games.

## Supported stores

| Store | How it works |
|---|---|
| **GOG, Epic Games, Amazon Games** | Sign in, install, play. No store launcher needed. |
| **Xbox and PC Game Pass** | The same, through Xodus, an unofficial client. |
| **EA app, Ubisoft Connect, Battle.net, Rockstar Games** | Their own launchers, each in its own tab. Experimental. PC Game Pass games from EA, Ubisoft and Blizzard too, once your accounts are linked. |
| **Any other game** | From its `.exe` or installer. |
| **Already downloaded** | Import the folder of a GOG, Epic, Amazon or Xbox game you own, or your GOG and Epic games from Heroic. Xbox: only folders downloaded by MGT Launcher or Xodus. |

- Steam isn't supported (yet).
- No game files, assets or artwork included.
- Not affiliated with any store or game maker.

## Tested games

- **[The list on macgametest.com](https://macgametest.com/games),** with each game's settings.
- Report how a game runs, or request a test, on the same page.

## Launch video

<a href="https://youtu.be/38du5EW04lo"><img src=".github/images/launch-video.jpg" width="640" alt="Watch the launch video on YouTube"></a>

[▶ Watch on YouTube](https://youtu.be/38du5EW04lo) (3:16)

## Wine

- **Wine 12.0-rc3,** built for ARM64. No Rosetta 2.
- About 200 patches, our own and from other projects.
- With Wine Mono 11.3.0, Wine Gecko 2.47.4 and GStreamer 1.28.6.

## Translators

They run the game's x86 code. Chosen per game, easy to change.

| Translator | Version | Games |
|---|---|---|
| **CrossArchitecture** | Apple's Game Porting Toolkit 4.0 beta 4 | 64-bit |
| **FEX** | main, 77f8921 | 32-bit and 64-bit |

## Graphics drivers

They turn the game's graphics into Metal. Picked for each game, easy to change.

| Driver | Version | For | Origin |
|---|---|---|---|
| **D3DMetal** | 4.0 beta 4 | DirectX 11 and 12, 64-bit | Apple |
| **MGT DXMT** | 3.1.1.23 | DirectX 10 to 12 | Based on DXMT and Alloy |
| **MTLd3D** | 0.21.0 | DirectX 8 and 9 | athei |
| **WineMetalGL** | 4.8.1 | OpenGL | MetalSharp |
| **MGT Kiln** | 1.86 | id Tech games on Vulkan | Our own, evolved from the renderer of DOOM Eternal Recomp by NightSightProductions |
| **KosmicKrisp** | 26.3.3 | Vulkan | Mesa |
| **MGT Detroit** | 26.3.1 | Detroit: Become Human | Custom driver for this game, based on KosmicKrisp |
| **MGT Orbit** | 1.1 | Kitten Space Agency | Custom driver for this game, based on MGT Kiln and the game's Mac port |

DLSS through MetalFX, ray tracing and HDR work in the games that support them.

## Unique features

- **No Rosetta 2.** Wine 12 is built for ARM64. Only the game's own code is translated.
- **Two translators.** Apple's CrossArchitecture and FEX, chosen per game. 32-bit games run too.
- **Eight graphics drivers in one app.** DirectX 8 to 12, OpenGL and Vulkan.
- **MGT Kiln.** Our own driver, tuned for id Tech games on Vulkan.
- **Drivers made for one game.** MGT Detroit for Detroit: Become Human, MGT Orbit for Kitten Space Agency.
- **Built-in fixes.** Part of Wine, FEX, the drivers and the app. They never change or remove your store games' files.
- **Xbox and PC Game Pass.** Install and play in the app, like GOG, Epic and Amazon games.
- **Downloads side by side.** Install from GOG, Epic, Amazon and Xbox at the same time. A big download doesn't hold up a
  small one. Epic games download one at a time.
- **Profiles for tested games.** Applied automatically when you install the game. New ones come without a new version of the
  app: it recommends them, you choose when to take them, and a game you played keeps its settings until you say otherwise.
- **Daily checks you can switch off.** Once a day the app asks GitHub for a newer version and macgametest.com (or GitHub) for
  new game profiles: no account, no game names, nothing about your Mac, and nothing is installed by itself. Both switches are on
  the first setup screen and in Settings > About.
- **Analyze for untested games.** Reads the game's files and suggests settings. You decide.
- **Simple to use, advanced if you like.** Frame limit, ray tracing, shader cache location, DLL overrides, and the
  Windows PC a game sees, saved for each game.
- **More than one display.** Choose the one a game opens on, saved for each game.
- **Shared Wine setups.** One setup for many games. Each keeps its own settings, also games from the store launchers.

## Good to know

- **This is a beta,** and running games on Wine on a Mac is far from perfect.
- **Some games run fine out of the box.** Some have issues, and some don't run at all.
- **Multiplayer games that need kernel-level anti-cheat don't run.**
- **Performance or memory usage can be a problem** in some games.
- **Steam isn't supported (yet).** The Windows version of Steam is bulky and doesn't run well on Wine. If support comes, we'll
  consider NotProton or a similar project.
- **A problem?** Help › Report a Problem… in the app, or contact@macgametest.com.

## Source

`app/` is the launcher, `runtime/` Wine and FEX, `drivers/` the graphics drivers. To build it: [BUILDING.md](BUILDING.md).
Each release has an archive with the source of its GPL and LGPL parts.

## Licence

[GPL-3.0 or later](LICENSE). The parts it includes keep their own licences.

D3DMetal and CrossArchitecture are Apple's and not open source. Apple's licence allows them for developing, testing and
evaluating games, and for non-commercial sharing only; that applies to you too if you share the app. It also works
without them.

Apple doesn't support or endorse this project. Game names, covers and logos belong to their owners.

## Credits

Thank you to everyone behind Wine, FEX, DXMT, Alloy, MTLd3D, WineMetalGL, Mesa, DOOM Eternal Recomp, the Mac port of
Kitten Space Agency, GStreamer, MoltenVK, Wine Mono, Wine Gecko, Legendary, gogdl, nile and Xodus, and for patches from
MetalSharp, Highball, athei and MetalHorizon.

Full list: [NOTICES.txt](NOTICES.txt) and [SOURCES.txt](licenses/SOURCES.txt).
