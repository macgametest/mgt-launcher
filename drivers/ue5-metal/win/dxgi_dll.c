/* dxgi.dll: the factory is ue5-metal's (d3d12core.dll), so a swap chain can present from its queues. */
#define COBJMACROS
#include <windows.h>
#include <dxgi1_6.h>

__declspec(dllimport) HRESULT WINAPI ue5m_CreateDXGIFactory2(UINT, REFIID, void **);

__declspec(dllexport) HRESULT WINAPI CreateDXGIFactory(REFIID r, void **o) { return ue5m_CreateDXGIFactory2(0, r, o); }
__declspec(dllexport) HRESULT WINAPI CreateDXGIFactory1(REFIID r, void **o) { return ue5m_CreateDXGIFactory2(0, r, o); }
__declspec(dllexport) HRESULT WINAPI CreateDXGIFactory2(UINT f, REFIID r, void **o) { return ue5m_CreateDXGIFactory2(f, r, o); }
__declspec(dllexport) HRESULT WINAPI DXGIGetDebugInterface1(UINT f, REFIID r, void **o) { if (o) *o = NULL; return E_NOINTERFACE; }
__declspec(dllexport) HRESULT WINAPI DXGIDeclareAdapterRemovalSupport(void) { return S_OK; }
