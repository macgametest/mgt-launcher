MGT Launcher __VERSION__
==================

Play Windows games on Apple silicon Macs. MGT Launcher brings its own Windows
environment (Wine for Apple silicon, with FEX or Apple's CrossArchitecture for
the games' x86 code), so it doesn't need Rosetta. It is free.

MGT Launcher includes no games. It installs and runs copies you own.


INSTALL
-------
Drag MGT Launcher to the Applications folder, then open it from there.
The app is signed and notarized by Apple.

Needs:
- A Mac with Apple silicon (M1 or later)
- macOS 26.5 or later. It is made and tested on macOS 27; on macOS 26
  only a few games were tried, on a virtual Mac with 26.5.
- About __SPACE__ for the app and its Windows setup, plus space for your games


ADD GAMES
---------
- GOG, Epic Games and Amazon Games: sign in from the app, then install or
  import games you already have on disk.
- Xbox: sign in from the app, then install games you own. It uses Xodus, an
  unofficial client: Microsoft does not support it.
- Ubisoft Connect, Rockstar Games, the EA app and Battle.net (all experimental):
  their own launchers run inside the app.
- Any other Windows game: Add Game, then choose its .exe or its installer.
- Heroic Games Launcher: games installed with Heroic can be imported.


GRAPHICS
--------
"Automatic" picks the graphics for each game, and is the best start. Each
game's settings let you try another option if a game doesn't start or
doesn't look right. Options marked Experimental work with many games, not
all of them.


WHERE THINGS ARE KEPT
---------------------
Settings, sign-ins, the Windows setups, logs and save backups:
  ~/Library/Application Support/MGT Launcher/
Store sign-ins stay on your Mac and are only sent to the store they
belong to.

To remove MGT Launcher: quit it, move it to the Trash, and delete the
folder above. Games you installed stay where you put them.


GOOD TO KNOW
------------
- Online games with anti-cheat usually don't work. Single-player games do
  best.
- Each game has a log (game window, Logs). It helps when something doesn't
  work.
- Not every Windows game runs. Results depend on the game and your Mac.


NO GAMES INCLUDED
-----------------
MGT Launcher contains no games and no artwork, shaders or program code
from any game. It runs copies you own, from your own store accounts or
your own disk. Game names, covers and logos belong to their owners;
covers are loaded from online stores and game databases while you use the
app.

MGT Launcher is not affiliated with Apple, Microsoft, GOG, Epic Games,
Amazon, Ubisoft, Rockstar Games, Electronic Arts, Blizzard Entertainment
or any game publisher.


LICENCE
-------
MGT Launcher is free software under the GNU General Public License,
version 3 or later. It includes Wine, FEX, MGT DXMT, MGT Kiln, WineMetalGL,
MTLd3D, KosmicKrisp and MGT Detroit (Mesa), GStreamer (with MoltenVK), Legendary, nile,
Xodus and other open source parts. Their licences are listed in the app (Settings,
About, Credits & Licenses) and in the app's Resources/licenses folder.
D3DMetal and CrossArchitecture are Apple's, unchanged and not open source.
Apple's licence allows use for developing, testing and evaluating games, and
passing them on for non-commercial purposes only.
The complete source of the GPL and LGPL parts, with MGT Launcher's
changes, is in the source archive published with this release.