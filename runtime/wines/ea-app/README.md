# The EA app's own Wine

The one Wine with one file more, the same as Ubisoft's: `ntdll.so` with patch 0001 (settings per program, from
`mgt-programs.conf` in the setup; without that file nothing changes). It is made from Rockstar's finished pack, without
compiling, after every build of that pack:

    runtime/wines/pack-from.sh ea-app rockstar

Only debug builds carry it (`app/scripts/build_app.sh`).
