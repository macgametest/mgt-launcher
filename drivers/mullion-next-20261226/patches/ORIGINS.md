# Patch origins: Mullion

Patches for Mullion Next of 2026-12-26 (https://github.com/dttdrv/mullion, main at 71baf66), Direct3D 10-12 on Metal, based on DXMT. The patches in this folder are applied in order. 0001, 0002, 0005, 0007, 0016 and 0019 are Mullion Next 2026-12-13's as they were; the others are refitted (each says how). Not here any more, because upstream does the same: 0017 (frame interpolation's size, 029fcf8), 0018 (`MULLION_CACHE_ROOT`), 0020 (archive files that failed to save), 0024 (#619). Each patch keeps the licence shown; Mullion is LGPL-2.1-or-later.

Sources named below:

- metalflight-mullion: https://github.com/AndreaCodinLife/metalflight-mullion

## This folder

| Patch | Origin | Licence |
|---|---|---|
| `0001-mgt-d3d11-Texture-with-unordered-access-needs-a-writable-texture-format.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0002-mgt-nvngx-Failure-codes-as-games-test-them-and-no-write-through-a-missing-result-pointer.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0003-mgt-d3d11-Repeated-writes-to-a-dynamic-or-staging-buffer-stay-within-a-memory-limit.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0004-mgt-Ordinary-memory-not-write-combined-for-the-buffers-and-textures-a-program-maps.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0005-mgt-build-Metal-shaders-are-compiled-from-standard-input.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0007-mgt-d3d12core-exports-D3D12SDKVersion-as-an-Agility-runtime-does.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0010-mgt-call-log-of-what-a-program-asks-Direct3D-12-and-DXGI-off-unless-MGT_CALL_LOG_DIR.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0012-mgt-d3d12-OpenSharedHandle-opens-a-Direct3D-11-shared-texture-with-MULLION_SHARED_TEXTURES-1.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0013-mgt-shared-textures-Direct3D-11-writers-and-Direct3D-12-readers-take-turns.patch` | MGT Launcher (follows metalflight-mullion 5777ba1 and 0753203) | LGPL-2.1-or-later |
| `0014-mgt-the-session-s-graphics-card-identity-its-LUID-an.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0015-mgt-winemetal-the-saved-shaders-of-another-version-stay.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0016-mgt-nvngx-Frame-Generation-is-offered-from-macOS-27.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0019-mgt-winemetal-MULLION_METAL_CACHE_ROOT-keeps-Metal-s-cache-on-the-startup-disk.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0021-mgt-d3d12-MGT_DISPATCH_LOG-logs-what-a-named-compute-pipeline-s-dispatches-are-given.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0022-mgt-a-typed-buffer-slot-given-a-structured-or-raw-view-reads-the-view-s-memory.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0023-mgt-no-frame-is-shown-while-the-layer-s-view-is-far-smaller-than-the-drawable.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0025-mgt-d3d12-ID3D12GraphicsCommandList10-the-newest-command-list.patch` | MGT Launcher | LGPL-2.1-or-later |
