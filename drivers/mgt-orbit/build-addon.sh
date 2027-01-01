#!/bin/zsh
# Builds MGT Orbit's add-on (addon/): one .NET library that the game loads at its start, with our settings tab, MetalFX's way
# into the game, fixes and speed-ups. Its own source, some of it from the native Mac port (MIT; ORIGINS.md).
# Output: out/<target>/mgt-orbit-addon (MgtOrbit.dll, 0Harmony.dll, shader-edits/, VERSION, VERSION.txt, licences).
# KSA_GAME: the game's .NET assemblies to compile against (never distributed).
set -euo pipefail
source "${0:A:h}/../common.sh"
HERE="$MGT_ROOT/drivers/mgt-orbit"; W="$MGT_BUILD/mgt-orbit-addon"; OUT="$MGT_OUT/mgt-orbit-addon"
KSA_GAME="${KSA_GAME:-$MGT_ROOT/private/ksa/ksa-6067}"
[[ -f "$KSA_GAME/KSA.dll" ]] || { echo "No KSA.dll in $KSA_GAME (set KSA_GAME to the game's folder)" >&2; exit 1; }
export NUGET_PACKAGES="$MGT_DL/nuget" DOTNET_CLI_HOME="$W/dotnet-home" DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
mkdir -p "$W/harmony"
# Harmony 2.4.3, which makes the changes in memory: the official package on nuget.org
H="$MGT_DL/lib.harmony.2.4.3.nupkg"
[[ -f "$H" ]] || curl -fsSL -o "$H" https://api.nuget.org/v3-flatcontainer/lib.harmony/2.4.3/lib.harmony.2.4.3.nupkg
echo "2f6b4ecdbaf67e2084908d6f6510e2d74cce4fb0160a4a0e206a8e0bf48bb135703d26138e0ae83607bdd1a89949a4017eaadcfe7bea357d1ef5566933569d6b  $H" \
  | shasum -a 512 -c - >/dev/null || { echo "Harmony's package is not the pinned one: $H" >&2; exit 1; }
unzip -o -q -j "$H" 'lib/net10.0/0Harmony.dll' -d "$W/harmony"
rm -rf "$W/src"; cp -R "$HERE/addon" "$W/src"
dotnet build "$W/src/MgtOrbit.csproj" -c Release -o "$W/bin" -v quiet --nologo -p:KsaDir="$KSA_GAME" -p:HarmonyDll="$W/harmony/0Harmony.dll" > "$W/build.log" 2>&1 \
  || { grep -E "error" "$W/build.log" | sed "s|$W/src/||g" | sort -u | head -30 >&2; exit 1; }
rm -rf "${OUT:?}"; mkdir -p "$OUT"
cp "$W/bin/MgtOrbit.dll" "$W/harmony/0Harmony.dll" "$HERE/addon/LICENSE-Harmony.txt" "$HERE/addon/LICENSE-ksa-macos-port.txt" "$OUT/"
cp -R "$HERE/addon/shader-edits" "$OUT/"; mkdir -p "$OUT/shader-edits/optimizations"
DIRTY=; [[ -z "$(git -C "$MGT_ROOT" status --porcelain -- drivers/mgt-orbit)" ]] || DIRTY=+
V="MGT Orbit $(<"$HERE/VERSION")$DIRTY"
C="$(git -C "$MGT_ROOT" log -1 --format=%h -- drivers/mgt-orbit)$DIRTY"
printf 'version=%s\ncommit=%s\nbuild=%s\ndetail=our own add-on\n' "$V" "$C" "$V" > "$OUT/VERSION"
echo "$V: MGT Orbit's add-on ($C)" > "$OUT/VERSION.txt"
no_paths "$OUT"
cat "$OUT/VERSION.txt"
