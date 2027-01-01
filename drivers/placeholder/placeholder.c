/* An empty 64-bit (ARM64X) module: no code but its entry point, no imports. build.sh marks it as Wine's placeholder. */
__declspec(dllexport) int mgt_placeholder;
int __stdcall DllMainCRTStartup(void *module, unsigned reason, void *reserved) { return 1; }
