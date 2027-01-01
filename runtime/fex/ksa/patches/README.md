# patches/fex-ksa-one: Kitten Space Agency's FEX on the one Wine

Applied after `patches/fex-xbox` (FEX 2610 + Highball's 34) and `patches/fex-one-2` (the one Wine's FEX) by
`scripts/build-fex-ksa.sh` -> `out/fex-ksa-one/libarm64ecfex-ksa.dll` (x64 module only). Not in any Wine: the
launcher's engine puts the file into Kitten Space Agency's own setup and names it there per launch (`MGT_SETUP_FEX`,
mgt-launcher `resources/Profiles/ksa.json`), only while the setup's Wine has the FEX this was built on
(`BASE.txt`: the sha256 of that Wine's `libarm64ecfex.dll`).

- 0001 = fex-ksa 0040: the image name is converted on the stack, not on the process heap (heap lock <-> FEX's
  ThreadCreationMutex deadlock while .NET maps hundreds of DLLs). Same code as for the main FEX; applies as is.
- 0002 = fex-ksa 0041: the library's name inside the file is `libarm64ecfex-ksa.dll` (Wine finds a builtin by that
  name; with the runtime's name it maps the Wine's own FEX instead).
- Not carried: fex-ksa 0042 / main FEX 0041 (flush <-> thread lock): that cycle came from main FEX 0002, which the one
  FEX does not have.
