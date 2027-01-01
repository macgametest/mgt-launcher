/* d3d12.dll: what programs link to. Every export forwards to d3d12core.dll (d3d12.def): ue5-metal's own core, never
   an Agility SDK's. */
#include <windows.h>
BOOL WINAPI DllMain(HINSTANCE i, DWORD r, void *x) { return TRUE; }
