# Games

What some games need in MGT Launcher, and what to expect from them. This is not a list of everything that runs, and not a
promise: a new version of a game, of macOS or of this app can change it, in both directions.

Unless a line says otherwise, the games were tried on an M5 Pro, with 1.1 beta 1 or the test versions just before it. Older
or smaller chips will be slower. "Store" is the one we tried; versions from other stores that MGT Launcher supports
should run too.

"Set up for you" means the app has a profile for the game: install it, press Play, and change nothing. For the others, the
settings to choose are listed. You find them in the game's window.

**The first start** of a game can take a few minutes and look frozen while its graphics are prepared. Let it finish. Later
starts are faster.

Does a game run better or worse for you? Please tell us: contact@macgametest.com, or Help › Report a Problem… in the app.

## The harder ones (experimental)

These took work, and a game update can break or improve them.

| Game | Store | How it runs | Good to know |
|---|---|---|---|
| Microsoft Flight Simulator (2020) | Xbox | OK. Set up for you: D3DMetal | At its first start the game downloads about 170 GB more in its own launcher. |
| Microsoft Flight Simulator 2024 | Xbox | OK. Set up for you: D3DMetal | The first start can take a few minutes. |
| ARC Raiders | Xbox | Well, but not tested for long online. Set up for you: D3DMetal | Anti-cheat, see below. If it stays open after you exit, press Stop. |
| THE FINALS | Xbox | Well, but not tested for long online. Set up for you: D3DMetal | Anti-cheat, see below. Leave Hide Wine off. If it stays open after you exit, press Stop. |
| Indiana Jones and the Great Circle | GOG, Xbox | Set up for you: MGT Kiln, with ray tracing | Needs an M3 or later. On an M4 we saw flicker and picture faults. |
| DOOM: The Dark Ages | Xbox | Set up for you: MGT Kiln, with ray tracing | Needs an M3 or later. Turn Variable Rate Shading off in the game, or dark areas show a grid of dots. The Battle.net version should run too; use Analyze to set it up. |
| DOOM Eternal BATTLEMODE | Xbox | Online matches work | Set up for you: MGT Kiln. Few people are playing. If the game stays on a notice at its first start, start it once without internet. |
| Detroit: Become Human | Epic | Set up for you: MGT Detroit | Its graphics are prepared once before the first start: about 25 minutes on an M5 Pro, longer on smaller Macs, and about 4.5 GB next to the game. |

**ARC Raiders and THE FINALS** are online games with anti-cheat, and their makers don't support playing on a Mac. They
use Denuvo Anti-Cheat, not Easy Anti-Cheat, and here it runs without the kernel driver it has on Windows. An update can end
that. We don't know what it means for your account. Play them at your own risk. We can't play online for long ourselves,
so if you do, please tell us how it goes.

## id Tech games

MGT Kiln takes their Vulkan graphics straight to Metal.

| Game | Store | Good to know |
|---|---|---|
| DOOM (2016) | GOG | Set up for you. Full screen and Command-Tab don't mix; Borderless stays up. |
| DOOM Eternal | GOG, Epic | Set up for you, with DLSS. Ray tracing needs an M3 or later. |
| Wolfenstein II: The New Colossus | GOG | Set up for you. |
| Wolfenstein: Youngblood | Xbox | Set up for you, with DLSS. Ray tracing needs an M3 or later. Online features aren't available. |

## Modern DirectX games

| Game | Store | Good to know |
|---|---|---|
| 007 First Light | Xbox | Set up for you: D3DMetal. MGT DXMT works too, but is much slower. |
| CONTROL Resonant | GOG | Set up for you: D3DMetal with DLSS. Tried on an M4. |
| SILENT HILL: Townfall | GOG | Set up for you: D3DMetal with DLSS. Tried on an M4. |
| Forza Horizon 6 | Xbox | Set up for you: D3DMetal. It prepares its shaders at the first start. |
| NINJA GAIDEN 4 | Xbox | Set up for you: D3DMetal. We played past the intro. |
| DEATHLOOP | Epic | Set up for you: D3DMetal. MGT DXMT works too. |
| God of War | GOG | Set up for you: D3DMetal. MGT DXMT is the alternative. |
| Middle-earth: Shadow of War | GOG | Set up for you: D3DMetal. MGT DXMT is the alternative. |
| The Witcher 3: Wild Hunt | GOG | Set up for you: D3DMetal with DLSS. MGT DXMT works too. Ray tracing works on both and costs a lot of speed; leave path tracing off. Leave Hide Wine on, or the game turns DLSS, frame generation and ray tracing off. |
| World War Z | Epic | Set up for you: D3DMetal. MGT DXMT works too, but is slower. |
| LEGO 2K Drive | Epic | Set up for you: D3DMetal on FEX, in DirectX 12. |
| Marvel's Midnight Suns | Epic | Set up for you: D3DMetal with DLSS on FEX, in DirectX 12. |

## Games from store launchers

Install and start them in the launcher's tab. The launchers are experimental.

| Game | Launcher | Good to know |
|---|---|---|
| Need for Speed Unbound | EA app | Runs with the settings it starts with. |
| Need for Speed (2016) | EA app | Set up for you: D3DMetal on FEX. |
| Mirror's Edge Catalyst | EA app | Set up for you: D3DMetal on FEX. |
| Star Wars Battlefront (2015) | EA app | Set up for you: D3DMetal. |
| Far Cry 3 | Ubisoft Connect | Set up for you: MGT DXMT. Choose DirectX 11 when it starts. |
| Far Cry 6 | Ubisoft Connect | Set up for you, on FEX. |
| Far Cry Primal | Ubisoft Connect | Set up for you: D3DMetal on FEX. Leave Hide Wine on. |
| Assassin's Creed IV Black Flag | Ubisoft Connect | Set up for you: MGT DXMT. |
| Assassin's Creed Mirage | Ubisoft Connect | Set up for you: D3DMetal with DLSS. |

A game with a profile ("Set up for you") starts with its settings when you install it in its launcher. For the others the app
looks at the game's files and picks the graphics.

## Older games

| Game | Store | Good to know |
|---|---|---|
| Fallout 3, Fallout: New Vegas | GOG | Set up for you: MTLd3D. |
| Mirror's Edge | GOG | Set up for you: MTLd3D. Set anti-aliasing to 2x or off; 8x costs about a fifth of the frame rate. |
| Amnesia: The Dark Descent, Rebirth and The Bunker | Epic | Set up for you: WineMetalGL. |
| Wolfenstein: The Old Blood | Epic | Set up for you: WineMetalGL. |

## Straight from its maker

| Game | Good to know |
|---|---|
| Kitten Space Agency | File › Install Kitten Space Agency… puts it in a Wine setup of its own, with MGT Orbit, our driver made for it. The game is still being made, so a new version can need a new version of ours. |

## What doesn't run

- Most online games with kernel-level anti-cheat.
- Games from Steam. Steam isn't supported.
