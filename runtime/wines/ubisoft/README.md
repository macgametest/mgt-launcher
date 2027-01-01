# The Ubisoft Wine

The one Wine with one changed file: `ntdll.so` with patch 0001 (settings per program, `mgt-programs.conf`). The patch
is a link to Rockstar's: one file for both.

The same `ntdll.so` is in Rockstar's finished pack, whose other patches change other modules. So this pack is made from
that one, without compiling: `runtime/wines/pack-from.sh ubisoft rockstar`. It refuses when that would not be the same
file; then `runtime/wines/build-pack.sh ubisoft` compiles it. After every build of the one Wine: Rockstar's pack first,
then this one.
