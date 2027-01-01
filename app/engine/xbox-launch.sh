#!/bin/sh
# Xbox launch. MGT Launcher runs `xodus-cli run <game folder> <this script>`; Xodus fetches the licence,
# decrypts the game's program to a RAM disk, then calls this script with the program's Z:\ path and the decrypted
# files open (WINE_DLL_FILE_MAP, which launch.py passes on to the game). This runs launch.py with the arguments MGT
# Launcher planned (MGT_XBOX_LAUNCH_ARGS, a JSON list, already holding --exe for the same program) on the Xbox Wine
# (MGT_WINE_ROOT). Xodus gave it Xodus's own HOME; the game gets the user's back (MGT_REAL_HOME).
R="$(cd "$(dirname "$0")/.." && pwd)"
[ -n "$MGT_REAL_HOME" ] && export HOME="$MGT_REAL_HOME"
export PYTHONDONTWRITEBYTECODE=1
exec "$R/python/bin/python3" -B -c '
import json, os, sys
script = sys.argv[1]
arguments = json.loads(os.environ["MGT_XBOX_LAUNCH_ARGS"])
os.execv(sys.executable, [sys.executable, "-B", script] + arguments)
' "$R/engine/launch.py"
