# Patch origins: MGT DXMT

Built from Flake's DXMT fork as published with Alloy Game Engine 3.1.1 (https://github.com/FlakeIdea/alloy, its DXMT at
87c7efb; source archive `alloy-engine-sources-dxmt-dx12-3.1.1-cx26.3-1.tar.gz`), based on 3Shain's DXMT
(https://github.com/3Shain/dxmt). `d3d11.dll` is built, as Alloy does it, from DXMT f0f9000 with the 26 patches of the
archive's `patches/dxmt-main`; those stay in the archive. Everything is LGPL-2.1-or-later, and so are the patches here.
MGT DXMT is not made or endorsed by either project.

`patches/all` goes into both source trees, `patches/d3d11` into the one `d3d11.dll` comes from, `patches/rest` into the
other one, each in the order of the names.

| Patch | Origin |
|---|---|
| `all/0001` | MGT Launcher (first made for our build of 3Shain's DXMT, `drivers/dxmt` until 2026-12-24) |
| `rest/0001` the NGX core's certificate is trusted | MGT Launcher, ported from Mullion's DXGI (dttdrv/mullion, `TrustNGXCertificate`) |
| `rest/0002`, `rest/0003` build on ARM64 | MGT Launcher |
| `rest/0004`, `d3d11/0001` general fixes | MGT Launcher (our Mullion patches 0002, 0003, 0004, 0007, 0008, 0011, 0014, 0024) |
| `rest/0005`, `d3d11/0002` the HUD's line | MGT Launcher |
| `rest/0006` DLSS is found and offered | MGT Launcher |
| `rest/0007`, `d3d11/0003` Direct3D 11-12 bridge | MGT Launcher (our Mullion patches 0012 and 0013; 0013 follows metalflight-mullion 5777ba1 and 0753203) |
| `rest/0008`, `rest/0009` ray tracing | MGT Launcher, ported from Mullion (dttdrv/mullion) |
| `rest/0010` Shader Model 6.8 | MGT Launcher, parts ported from Mullion |
| `rest/0011` to `rest/0015` | MGT Launcher |
| `rest/0016`, `d3d11/0004` tiny views, plain views in typed slots | MGT Launcher (our Mullion patches 0022 and 0023) |
| `d3d11/0005` Direct3D 11 keeps the d3d12.dll it calls | MGT Launcher |
| `rest/0017` a Windows PC's level and shader model, the call log | MGT Launcher (the log: our Mullion patch 0010) |
| `rest/0018` a mad as two operations in Direct3D 12, for a game that asks (Shadow of the Tomb Raider) | MGT Launcher; the option and the converter's part are DXMT's (`d3d11.defuseFma`) |
| `rest/0019` tiled resources | MGT Launcher, after Mullion (dttdrv/mullion): its Metal findings and parts of its code |
| `rest/0020` to `rest/0023` a 3D texture's size, W slices, pipelines ready at once, ordered views, for a game that asks (Flight Simulator) | MGT Launcher |
| `rest/0024` to `rest/0027` Shader Model 6 corrections, Direct3D 11 textures by global handle, compressed textures that shaders write, ID3D12Device11 and 12 | MGT Launcher |
| `rest/0028` enhanced barriers, memory that changes hands | MGT Launcher |
| `rest/0029` pipeline libraries | MGT Launcher |
| `rest/0030` ID3D12GraphicsCommandList8 to 10 | MGT Launcher; the interfaces after Microsoft's documents, the depth bias rule after the notes of Mullion's test (vkd3d-proton's `test_dynamic_depth_bias`), no code of either |
| `rest/0031` HDR and colours follow the display named for the program | MGT Launcher |
