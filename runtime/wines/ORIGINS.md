# Patch origins: Store launcher Wine files

Patches for the extra Wine files some store launchers get (Battle.net, EA app, Rockstar Games Launcher, Ubisoft Connect), applied on top of the one Wine (Wine 11.23 with the patches in `runtime/wine`). Each patch keeps the licence shown; Wine is LGPL-2.1-or-later.

## `battlenet/patches/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-mgt-ntdll-settings-per-program-from-a-file-in-the-setup.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0002-kernelbase-VirtualProtect-reports-an-old-PAGE_WRITECOPY-as-PAGE_READWRITE.patch` | wine-staging, ntdll-WRITECOPY 0010 (Fabian Maurer) and 0011 (Aida Jonikienė) | LGPL-2.1-or-later |
| `0003-kernelbase-Battle.net-composites-its-pages-without-the-GPU.patch` | MGT Launcher, after MetalSharp-Wine 0190 (Radim Vesely) | LGPL-2.1-or-later |
| `0004-mgt-server-every-file-and-folder-reads-back-as-full-access.patch` | MGT Launcher (the idea of answering Battle.net's Agent with permissive permissions: MetalSharp-Wine 0021, Radim Vesely; no code from it) | LGPL-2.1-or-later |

## `ea-app/patches/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-mgt-ntdll-settings-per-program-from-a-file-in-the-setup.patch` | MGT Launcher | LGPL-2.1-or-later |

## `rockstar/patches/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-mgt-ntdll-settings-per-program-from-a-file-in-the-setup.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0002-mgt-winemac-Quit-ends-a-store-launcher-s-whole-session.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0004-mgt-win32u-MGT_KEEP_MINIMIZED-a-minimized-window-is-restored-only-from-the-Mac.patch` | MGT Launcher | LGPL-2.1-or-later |

## `ubisoft/patches/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-mgt-ntdll-settings-per-program-from-a-file-in-the-setup.patch` | MGT Launcher | LGPL-2.1-or-later |
