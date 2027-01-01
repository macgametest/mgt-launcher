# Patch origins: Wine

Patches for Wine 12.0-rc3 (https://www.winehq.org), applied in the order of `runtime/wine/series/arm64`: `base/`, then `mgt/`, with `global/` between mgt 0079 and 0081. Each patch keeps the licence shown; Wine is LGPL-2.1-or-later.

Sources named below:

- MetalSharp-Wine (MetalSharp): https://github.com/metalsharp/MetalSharp-Wine
- athei/wine: https://github.com/athei/wine
- Highball (highball-engine, Gauthier Piarrette and contributors): https://github.com/gauthierpiarrette/highball-engine
- MetalHorizon (MetalHorizon-FH6-Mac-Launcher), GPL-3.0: https://github.com/alexandreunitypro/MetalHorizon-FH6-Mac-Launcher
- wine-staging (Wine-Staging): https://gitlab.winehq.org/wine/wine-staging (patches `0126` to `0132` are its files, unchanged, each with its author's header)

In `base/` the second number in a file name is the patch's number in Highball's or MetalHorizon's series. In `mgt/`, "main-Wine-NNNN" is the patch's number in MGT Launcher's earlier Wine series, and "msNNNN" is MetalSharp-Wine's own number.

MetalHorizon's patches are GPL-3.0, not LGPL. Two of our base patches (0039, 0041) change lines its 0100 adds.

## `base/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-0003-ntdll-winedllpath-prepend.patch` | Highball (Wine patch 0003) | LGPL-2.1-or-later |
| `0004-0022-ntdll-arm64-macos-fp-trap-sigill.patch` | Highball (Wine patch 0022) | LGPL-2.1-or-later |
| `0005-0023-loader-arm64-macos-4k-pages.patch` | Highball (Wine patch 0023) | LGPL-2.1-or-later |
| `0006-0024-ntdll-arm64-macos-4k-pages-initial-process.patch` | Highball (Wine patch 0024) | LGPL-2.1-or-later |
| `0007-0025-ntdll-arm64-macos-id-registers.patch` | Highball (Wine patch 0025) | LGPL-2.1-or-later |
| `0008-0026-ntdll-aarch64-xstate-layout.patch` | Highball (Wine patch 0026) | LGPL-2.1-or-later |
| `0009-0027-ntdll-arm64ec-x64-state-through-context.patch` | Highball (Wine patch 0027) | LGPL-2.1-or-later |
| `0010-0028-ntdll-arm64ec-x64-information-through-emulator.patch` | Highball (Wine patch 0028) | LGPL-2.1-or-later |
| `0011-0029-ntdll-arm64ec-x64-debug-registers.patch` | Highball (Wine patch 0029) | LGPL-2.1-or-later |
| `0012-0030-unixlib-host-libraries-next-to-wine.patch` | Highball (Wine patch 0030) | LGPL-2.1-or-later |
| `0014-0033-ntdll-macos-skip-host-mappings-in-free-area-sea.patch` | Highball (Wine patch 0033) | LGPL-2.1-or-later |
| `0015-0034-advapi32-credenumerate-empty-keychain-is-not-an.patch` | Highball (Wine patch 0034) | LGPL-2.1-or-later |
| `0016-0035-kernelbase-per-exe-command-line-append.patch` | Highball (Wine patch 0035) | LGPL-2.1-or-later |
| `0017-0037-ffmpeg-arm64ec-yuv2rgb-narrow-blue-sums-first.patch` | Highball (Wine patch 0037) | LGPL-2.1-or-later |
| `0018-0038-winemac-per-program-metal-shader-cache-folder.patch` | Highball (Wine patch 0038) | LGPL-2.1-or-later |
| `0019-0039-ntdll-macos-vm-counters-from-the-physical-footp.patch` | Highball (Wine patch 0039) | LGPL-2.1-or-later |
| `0020-0040-mfmediaengine-events-from-a-work-queue-thread-n.patch` | Highball (Wine patch 0040) | LGPL-2.1-or-later |
| `0021-0041-ntdll-arm64ec-the-x64-state-on-an-unhandled-exc.patch` | Highball (Wine patch 0041) | LGPL-2.1-or-later |
| `0022-0042-ntdll-arm64ec-rtliseccode-above-the-user-addres.patch` | Highball (Wine patch 0042) | LGPL-2.1-or-later |
| `0023-0043-ntdll-arm64ec-a-program-sees-its-own-page-prote.patch` | Highball (Wine patch 0043) | LGPL-2.1-or-later |
| `0024-0044-ntdll-globalroot-dos-file-paths.patch` | Highball (Wine patch 0044) | LGPL-2.1-or-later |
| `0025-0045-ntdll-arm64-macos-top-down-high-addresses.patch` | Highball (Wine patch 0045) | LGPL-2.1-or-later |
| `0026-0046-ntdll-arm64ec-track-executable-data-mappings.patch` | Highball (Wine patch 0046) | LGPL-2.1-or-later |
| `0027-0047-ntdll-arm64ec-preserve-guest-memory-region-size.patch` | Highball (Wine patch 0047) | LGPL-2.1-or-later |
| `0029-0049-ntdll-arm64ec-track-direct-image-mappings.patch` | Highball (Wine patch 0049) | LGPL-2.1-or-later |
| `0030-0050-ntdll-arm64ec-restore-direct-syscall-return-reg.patch` | Highball (Wine patch 0050) | LGPL-2.1-or-later |
| `0031-0051-kernel32-arm64ec-import-export-prologues.patch` | Highball (Wine patch 0051) | LGPL-2.1-or-later |
| `0032-0052-ntdll-arm64-macos-map-jit-and-direct-continue.patch` | Highball (Wine patch 0052) | LGPL-2.1-or-later |
| `0033-0053-opengl32-es2-compat-calls-in-legacy-contexts.patch` | Highball (Wine patch 0053) | LGPL-2.1-or-later |
| `0034-0100-blackwell-xbox-on-wine-11.18-arm64.patch` | MetalHorizon (Wine patch 0100) | GPL-3.0 |
| `0035-0101-ntdll-dualstack-ipv4-options.patch` | MetalHorizon (Wine patch 0101) | GPL-3.0 |
| `0036-0102-gameinput-xinput-pads-as-xbox.patch` | MetalHorizon (Wine patch 0102) | GPL-3.0 |
| `0037-0051-for-11.22-two-new-import-entries-of-11.22-s-ker.patch` | MGT Launcher (adds newer Wine's import entries to Highball's 0051) | LGPL-2.1-or-later |
| `0039-0100-for-11.22-SIO_UDP_NETRESET-is-handled-by-11.22-.patch` | MGT Launcher (removes a case from MetalHorizon's 0100 that newer Wine handles itself) | GPL-3.0 (edits lines of MetalHorizon's 0100) — to check |
| `0040-loader-find-ntdll.so-beside-the-links-to-a-bundled-l.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0041-ntdll-MetalHorizon-s-FHTRACE-lines-on-the-trace-chan.patch` | MGT Launcher (moves the log lines MetalHorizon's 0100 adds from ERR to TRACE) | GPL-3.0 (edits lines of MetalHorizon's 0100) — to check |
| `0042-win32u-Enable-portability-enumeration-for-Vulkan-ins.patch` | MetalSharp (MetalSharp-Wine), by Avery Felts | LGPL-2.1-or-later |
| `0043-win32u-Use-KHR-surface-swapchain_maintenance1-when-t.patch` | MGT Launcher | LGPL-2.1-or-later |

## `global/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-mgt-winemac-ActivateKeyboardLayout-posts-the-IME-state-only-on-a-change.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0002-mgt-ntdll-lost-alerts-under-FEX-WoW64-are-passed-on.patch` | MGT Launcher | LGPL-2.1-or-later |

## `mgt/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-main-Wine-0009-dnsapi-part-a-.local-host-name-is-ans.patch` | MetalSharp (MetalSharp-Wine); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0002-main-Wine-0012-winemac.drv-Run-OnMainThread-blocks-d.patch` | MetalSharp (MetalSharp-Wine) | LGPL-2.1-or-later |
| `0003-main-Wine-0015-ntdll-Don-t-apply-executable-memory-w.patch` | MetalSharp (MetalSharp-Wine) | LGPL-2.1-or-later |
| `0004-main-Wine-0041-ntdll-wow64-Notify-the-target-s-emula.patch` | MetalSharp (MetalSharp-Wine) | LGPL-2.1-or-later |
| `0005-main-Wine-0082-server-on-macOS-write_process_memory-.patch` | MetalSharp (MetalSharp-Wine) | LGPL-2.1-or-later |
| `0006-main-Wine-1003-winemac.drv-Show-launcher-provided-pr.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0007-main-Wine-1004-winemac.drv-Only-take-Dock-icon-snaps.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0008-main-Wine-1007-win32u-No-host-pointer-import-for-unm.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0009-main-Wine-1008-winegstreamer-Add-VP8-VP9-HEVC-and-AV.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0010-main-Wine-1009-winemac-macdrv_functions-for-MTLd3D-o.patch` | athei/wine (commit acb10298dc); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0011-main-Wine-1010-ntdll-Skip-reserved-areas-that-the-al.patch` | athei/wine (commit 7d58e47b74) | LGPL-2.1-or-later |
| `0012-main-Wine-1011-ntdll-kernel32-WINE_LARGE_ADDRESS_AWA.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0013-main-Wine-1012-ms0083-ntdll-QueryWorkingSetEx-reads-.patch` | MetalSharp (MetalSharp-Wine patch 0083) | LGPL-2.1-or-later |
| `0014-main-Wine-1016-ms0020-kernelbase-Launcher-compatibil.patch` | MetalSharp (MetalSharp-Wine patch 0020) | LGPL-2.1-or-later |
| `0015-main-Wine-1017-ms0022-services-Longer-pipe-timeout-p.patch` | MetalSharp (MetalSharp-Wine patch 0022) | LGPL-2.1-or-later |
| `0016-main-Wine-1018-ms0024-ws2_32-Emulate-the-Epic-EOS-In.patch` | MetalSharp (MetalSharp-Wine patch 0024); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0017-main-Wine-1021-ms0023-shell32-Pre-create-KFDF_PRECRE.patch` | MetalSharp (MetalSharp-Wine patch 0023) | LGPL-2.1-or-later |
| `0018-main-Wine-1022-ms0025-win32u-Keep-WM_PAINT-fair-for-.patch` | MetalSharp (MetalSharp-Wine patch 0025) | LGPL-2.1-or-later |
| `0019-main-Wine-1023-ms0027-faudio-Fix-heap-corruption-whe.patch` | MetalSharp (MetalSharp-Wine patch 0027) | LGPL-2.1-or-later |
| `0020-main-Wine-1024-ms0029-winemac.drv-release-modifiers-.patch` | MetalSharp (MetalSharp-Wine patch 0029); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0021-main-Wine-1025-ms0031-winemac.drv-Don-t-switch-the-g.patch` | MetalSharp (MetalSharp-Wine patch 0031) | LGPL-2.1-or-later |
| `0022-main-Wine-1018-the-fitted-hunk-the-Epic-response-hoo.patch` | MetalSharp (MetalSharp-Wine patch 0024); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0024-main-Wine-1026-ms0061-winevulkan-Convert-VkPhysicalD.patch` | MetalSharp (MetalSharp-Wine patch 0061) | LGPL-2.1-or-later |
| `0025-main-Wine-1027-ms0077-ntdll-a-lock-NtLockFile-takes-.patch` | MetalSharp (MetalSharp-Wine patch 0077) | LGPL-2.1-or-later |
| `0027-main-Wine-1029-ms0092-win32u-Don-t-let-a-hung-window.patch` | MetalSharp (MetalSharp-Wine patch 0092) | LGPL-2.1-or-later |
| `0028-main-Wine-1030-ms0123-win32u-Vulkan-initialization-s.patch` | MetalSharp (MetalSharp-Wine patch 0123) | LGPL-2.1-or-later |
| `0029-main-Wine-1031-ms0126-ntdll-Start-an-x64-thread-ente.patch` | MetalSharp (MetalSharp-Wine patch 0126) | LGPL-2.1-or-later |
| `0030-main-Wine-1035-ms0134-ntdll-wineboot-Report-the-emul.patch` | MetalSharp (MetalSharp-Wine patch 0134) | LGPL-2.1-or-later |
| `0031-main-Wine-1037-ms0136-win32u-Faster-cold-program-sta.patch` | MetalSharp (MetalSharp-Wine patch 0136) | LGPL-2.1-or-later |
| `0032-main-Wine-1047-ms0069-ntdll-Optional-QoS-classes-for.patch` | MetalSharp (MetalSharp-Wine patch 0069); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0033-main-Wine-1049-ms0140-setupapi-Skip-a-Wine-source-di.patch` | MetalSharp (MetalSharp-Wine patch 0140) | LGPL-2.1-or-later |
| `0034-main-Wine-1050-mgt-ntdll-WINE_ASLR-switch.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0035-main-Wine-1051-mgt-winemac-GetKeyNameText-unknown-co.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0036-main-Wine-1053-ms0144-ntdll-Report-a-path-through-a-.patch` | MetalSharp (MetalSharp-Wine patch 0144) | LGPL-2.1-or-later |
| `0037-main-Wine-1054-ms0145-ntdll-Tell-a-thread-that-restr.patch` | MetalSharp (MetalSharp-Wine patch 0145); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0038-main-Wine-1055-ms0146-server-Return-a-process-s-memo.patch` | MetalSharp (MetalSharp-Wine patch 0146) | LGPL-2.1-or-later |
| `0039-main-Wine-1056-ms0147-server-Report-unreadable-memor.patch` | MetalSharp (MetalSharp-Wine patch 0147) | LGPL-2.1-or-later |
| `0040-main-Wine-1058-ms0149-ws2_32-Resolve-the-computer-s-.patch` | MetalSharp (MetalSharp-Wine patch 0149) | LGPL-2.1-or-later |
| `0041-main-Wine-1059-ms0150-server-Keep-a-TCP-address-with.patch` | MetalSharp (MetalSharp-Wine patch 0150); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0042-main-Wine-1060-ms0151-server-Try-a-send-or-receive-o.patch` | MetalSharp (MetalSharp-Wine patch 0151) | LGPL-2.1-or-later |
| `0043-main-Wine-1061-ms0152-ntdll-Give-socket-options-thei.patch` | MetalSharp (MetalSharp-Wine patch 0152); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0044-main-Wine-1062-ms0153-ntdll-Allow-copy-on-write-prot.patch` | MetalSharp (MetalSharp-Wine patch 0153); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0045-main-Wine-1063-ms0154-ntdll-Answer-selector-queries-.patch` | MetalSharp (MetalSharp-Wine patch 0154) | LGPL-2.1-or-later |
| `0046-main-Wine-1064-ms0155-ntdll-Open-write-watched-pages.patch` | MetalSharp (MetalSharp-Wine patch 0155); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0047-main-Wine-1065-ms0156-server-Let-a-TCP-socket-connec.patch` | MetalSharp (MetalSharp-Wine patch 0156) | LGPL-2.1-or-later |
| `0048-main-Wine-1066-ms0157-ntdll-Implement-IP_UNICAST_IF-.patch` | MetalSharp (MetalSharp-Wine patch 0157) | LGPL-2.1-or-later |
| `0049-main-Wine-1069-mgt-ntdll-QueryWorkingSetEx-reports-u.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0050-main-Wine-1071-mgt-kernelbase-Hide-wine-exports-from.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0051-main-Wine-1072-mgt-ws2_32-Own-host-name-without-loop.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0052-main-Wine-1073-mgt-d3dx9-d3dx11-Return-E_NOTIMPL-fro.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0053-main-Wine-1074-mgt-winecoreaudio-Half-a-period-devic.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0054-main-Wine-1077-1080-ARM64EC-x64-code-that-opens-an-A.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0055-main-Wine-1081-mgt-stable-computer-name-volume-seria.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0056-main-Wine-1082-mgt-ntdll-stable-volume-serials-in-th.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0057-main-Wine-1083-mgt-mountmgr-volume-seed-from-the-reg.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0058-main-Wine-1084-mgt-ntdll-Keep-FPCR-across-a-user-mod.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0059-main-Wine-1085-mgt-kernelbase-Ubisoft-Connect-browse.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0060-main-Wine-1086-ms0091-win32u-Draw-child-windows-whos.patch` | MetalSharp (MetalSharp-Wine patch 0091); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0061-main-Wine-1087-ms0168-win32u-winemac.drv-a-child-win.patch` | MetalSharp (MetalSharp-Wine patch 0168); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0062-main-Wine-1088-ms0056-kernelbase-ntdll-Keep-Chromium.patch` | MetalSharp (MetalSharp-Wine patch 0056) | LGPL-2.1-or-later |
| `0063-main-Wine-1089-ms0099-winemac.drv-Bring-Wine-to-the-.patch` | MetalSharp (MetalSharp-Wine patch 0099) | LGPL-2.1-or-later |
| `0064-main-Wine-1090-mgt-kernelbase-Ubisoft-Connect-rule-n.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0065-main-Wine-1091-ms0040-ntdll-verified-PE-patches-Ubis.patch` | MetalSharp (MetalSharp-Wine patch 0040) | LGPL-2.1-or-later |
| `0066-main-Wine-1048-the-context-half-an-x64-context-conve.patch` | MetalSharp (MetalSharp-Wine patch 0138); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0067-main-Wine-1039-ms0035-ntdll-server-Add-msync-shared-.patch` | MetalSharp (MetalSharp-Wine patch 0035) | LGPL-2.1-or-later |
| `0068-main-Wine-1040-ms0037-msync-Fixes-for-arm64-macOS-an.patch` | MetalSharp (MetalSharp-Wine patch 0037) | LGPL-2.1-or-later |
| `0069-main-Wine-1041-ms0046-server-Initialize-the-thread-s.patch` | MetalSharp (MetalSharp-Wine patch 0046) | LGPL-2.1-or-later |
| `0070-main-Wine-1042-ms0047-server-Don-t-walk-the-msync-mu.patch` | MetalSharp (MetalSharp-Wine patch 0047) | LGPL-2.1-or-later |
| `0071-main-Wine-1043-ms0070-ntdll-msync-absolute-timeouts-.patch` | MetalSharp (MetalSharp-Wine patch 0070) | LGPL-2.1-or-later |
| `0072-main-Wine-1044-ms0116-ntdll-No-file-descriptor-per-i.patch` | MetalSharp (MetalSharp-Wine patch 0116) | LGPL-2.1-or-later |
| `0073-main-Wine-1045-ms0078-msync-on-by-default.patch` | MetalSharp (MetalSharp-Wine patch 0078) | LGPL-2.1-or-later |
| `0074-main-Wine-1046-mgt-server-Regenerate-protocol-for-ms.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0075-main-Wine-1019-mgt-ntdll-diagnose-usr2-context-targe.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0076-main-Wine-1034-tell-the-emulator-about-every-data-se.patch` | MetalSharp (MetalSharp-Wine patch 0132); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0077-main-Wine-1032-the-WoW64-half-tell-the-32-bit-emulat.patch` | MetalSharp (MetalSharp-Wine patch 0128); refitted by MGT Launcher | LGPL-2.1-or-later |
| `0078-ntdll-winemac.drv-read-Highball-s-switches-as-MGT_-f.patch` | MGT Launcher (mentions Highball: its switch names) | LGPL-2.1-or-later |
| `0079-kernelbase-MGT_DONOTRUN-programs-a-game-must-not-sta.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0081-mgt-win32u-the-device-list-shows-one-graphics-card-i.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0082-mgt-win32u-one-identity-LUID-and-VideoID-for-the-dev.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0083-mgt-wined3d-report-the-session-s-graphics-card-ident.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0084-mgt-win32u-Vulkan-keeps-the-GPU-s-own-name.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0085-mgt-wbemprox-the-graphics-card-s-maker-in-Win32_Vide.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0086-mgt-nsiproxy-network-addresses-and-adapter-GUIDs-tha.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0087-mgt-ntdll-a-fixed-PC-maker-and-model.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0088-mgt-win32u-with-one-GPU-every-Vulkan-driver-s-device.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0089-mgt-ntdll-a-builtin-s-imports-are-found-in-the-system-directory.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0090-mgt-d3dcompiler-Microsoft-s-compiler-first-when-there-is-one.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0091-mgt-server-waiting-requests-follow-a-replaced-socket-fd.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0092-mgt-win32u-hardware-GPU-scheduling-with-an-NVIDIA-card.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0093-mgt-ntdll-the-padding-of-the-basic-system-information-is-zero.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0094-mgt-ntdll-start-every-process-by-a-loader-path-of-one-length.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0095-mgt-win32u-update_surface_region-without-the-user-lock-upstream-MR-12323.patch` | Wine (upstream merge request 12323, commit 32209405df65, Zhiyi Zhang, CodeWeavers; https://gitlab.winehq.org/wine/wine/-/merge_requests/12323), unchanged | LGPL-2.1-or-later |
| `0096-mgt-ntdll-an-L3-cache-in-the-CPU-report-on-Apple-silicon.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0097-mgt-ntdll-data-views-only-to-an-emulator-that-knows-them.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0098-mgt-ntdll-a-suspended-thread-in-macOS-code-goes-on-there.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0099-mgt-ntdll-the-graphics-card-s-key-keeps-the-driver-version-of-the-chosen-card.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0100-mgt-ntdll-x64-events-and-flushes-as-on-Windows-with-CrossArchitecture.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0101-mgt-xgameruntime-stays-loaded-and-one-provider-block-per-operation.patch` | MGT Launcher, on Wine's xgameruntime | LGPL-2.1-or-later |
| `0102-mgt-mfplat-MGT_VIDEO_IN_MEMORY-decodes-films-into-system-memory.patch` | MGT Launcher, on Wine's mfplat | LGPL-2.1-or-later |
| `0104-mgt-ntdll-winemac-every-program-by-its-own-name-on-the-Mac.patch` | MGT Launcher, on Wine's ntdll and Mac driver | LGPL-2.1-or-later |
| `0105-mgt-wineboot-MGT_QUIET_SETUP-no-being-updated-box.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0106-mgt-ntdll-settings-per-program-from-a-file-in-the-setup.patch` | MGT Launcher (was the store launchers' Wine packs' 0001) | LGPL-2.1-or-later |
| `0107-mgt-winemac-Quit-ends-a-store-launcher-s-whole-session.patch` | MGT Launcher (was Rockstar's pack 0002) | LGPL-2.1-or-later |
| `0108-mgt-win32u-MGT_KEEP_MINIMIZED-a-minimized-window-is-restored-only-from-the-Mac.patch` | MGT Launcher (was Rockstar's pack 0004) | LGPL-2.1-or-later |
| `0109-mgt-ntdll-store-launcher-alerts-on-watched-registry-keys-and-a-trace.patch` | MGT Launcher (was the store packs' 0005, Battle.net's 0008) | LGPL-2.1-or-later |
| `0110-mgt-ntdll-a-tile-s-arguments-added-to-its-program-s-command-line.patch` | MGT Launcher (was the store packs' 0006) | LGPL-2.1-or-later |
| `0111-mgt-registry-a-watched-game-entry-is-saved-to-disk-soon.patch` | MGT Launcher (was the store packs' 0007, Battle.net's 0009) | LGPL-2.1-or-later |
| `0112-ntdll-ARM64EC-passes-Wow64PrepareForException-the-exception-record.patch` | MGT Launcher (was Battle.net's pack 0005) | LGPL-2.1-or-later |
| `0113-kernelbase-Battle.net-composites-its-pages-without-the-GPU.patch` | MGT Launcher, after MetalSharp-Wine 0190 (Radim Vesely) (was Battle.net's pack 0003) | LGPL-2.1-or-later |
| `0114-mgt-kernelbase-MGT_BATTLENET_WINE-an-old-PAGE_WRITECOPY-reads-back-as-PAGE_READWRITE.patch` | wine-staging, ntdll-WRITECOPY 0010 (Fabian Maurer) and 0011 (Aida Jonikienė), behind MGT Launcher's switch (was Battle.net's pack 0002) | LGPL-2.1-or-later |
| `0115-mgt-server-MGT_BATTLENET_WINE-every-file-and-folder-reads-back-as-full-access.patch` | MGT Launcher (the idea of answering Battle.net's Agent with permissive permissions: MetalSharp-Wine 0021, Radim Vesely; no code from it) (was Battle.net's pack 0004) | LGPL-2.1-or-later |
| `0116-mgt-ntdll-MGT_BATTLENET_WINE-Battle.net-s-emulator-settings.patch` | MGT Launcher (was Battle.net's pack 0007 and 0010) | LGPL-2.1-or-later |
| `0117-mgt-ntdll-MGT_DLL_LAYERS-a-DLL-of-ours-in-front-of-a-builtin-DLL.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0118-mgt-ntdll-server-msync-waits-on-several-objects-without-the-server.patch` | MGT Launcher, on the code of 0067 to 0073 (MetalSharp) | LGPL-2.1-or-later |
| `0119-mgt-ntdll-server-msync-hands-an-event-s-signal-to-the-waiting-thread.patch` | MGT Launcher, on the code of 0067 to 0073 (MetalSharp) and 0118; the way Linux' ntsync hands a signal over, no code of it | LGPL-2.1-or-later |
| `0120-mgt-winhttp-a-WebSocket-upgrade-sends-Connection-Upgrade.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0121-mgt-kernelbase-SetNamedPipeHandleState-on-a-pipe-from-a-Unix-parent.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0122-mgt-kernelbase-ntdll-Electron-apps-keep-the-GPU-in-process.patch` | MGT Launcher, on 0062 (Wine 1088, MetalSharp 0056) | LGPL-2.1-or-later |
| `0123-mgt-ntdll-open-Xodus-mapped-images-by-name.patch` | MGT Launcher, on the Xodus mapping code of base 0034 | LGPL-2.1-or-later |
| `0124-mgt-xgameruntime-owned-add-ons-from-the-account-licence.patch` | MGT Launcher, on the Xbox runtime (xstore.c) of base 0034 | LGPL-2.1-or-later |
| `0125-mgt-xgameruntime-the-game-licence-from-the-account-licence.patch` | MGT Launcher, on the Xbox runtime (xstore.c) of base 0034 and 0124 | LGPL-2.1-or-later |
| `0126-staging-include-Remove-interfaces-already-define-in-msxml6.i.patch` | wine-staging, `patches/msxml3-FreeThreadedXMLHTTP60` (staging 7f2b0278e9a7, Wine bug 50900), unchanged: 0001 (Alistair Leslie-Hughes) | LGPL-2.1-or-later |
| `0127-staging-msxml3-Implement-FreeThreadedXMLHTTP60.patch` | wine-staging, `patches/msxml3-FreeThreadedXMLHTTP60` (staging 7f2b0278e9a7, Wine bug 50900), unchanged: 0002 (Rémi Bernon) | LGPL-2.1-or-later |
| `0128-staging-msxml3-Implement-IXMLHTTPRequest3-SetProperty.patch` | wine-staging, `patches/msxml3-FreeThreadedXMLHTTP60` (staging 7f2b0278e9a7, Wine bug 50900), unchanged: 0003 (Alistair Leslie-Hughes) | LGPL-2.1-or-later |
| `0129-staging-msxml3-Correct-xml_http_request_2_GetResponseHeader.patch` | wine-staging, `patches/msxml3-FreeThreadedXMLHTTP60` (staging 7f2b0278e9a7, Wine bug 50900), unchanged: 0004 (Alistair Leslie-Hughes) | LGPL-2.1-or-later |
| `0130-staging-msxml3-Treat-body-as-data-array-in-xml_http_request_.patch` | wine-staging, `patches/msxml3-FreeThreadedXMLHTTP60` (staging 7f2b0278e9a7, Wine bug 50900), unchanged: 0005 (Paul Gofman) | LGPL-2.1-or-later |
| `0131-staging-msxml3-Try-to-get-body-size-from-stream-in-xml_http_.patch` | wine-staging, `patches/msxml3-FreeThreadedXMLHTTP60` (staging 7f2b0278e9a7, Wine bug 50900), unchanged: 0006 (Paul Gofman) | LGPL-2.1-or-later |
| `0132-staging-msxml3-Don-t-fail-xml_http_request_2_IRtwqAsyncCallb.patch` | wine-staging, `patches/msxml3-FreeThreadedXMLHTTP60` (staging 7f2b0278e9a7, Wine bug 50900), unchanged: 0007 (Paul Gofman) | LGPL-2.1-or-later |
| `0133-mgt-server-ntdll-a-program-Xodus-hands-over-is-named-by-its-own-path.patch` | MGT Launcher, on the Xodus mapping code of base 0034 and 0123 | LGPL-2.1-or-later |
| `0134-mgt-server-program-numbers-begin-at-1000.patch` | MGT Launcher | LGPL-2.1-or-later |
| `0136-main-ntdll-16-bytes-below-a-resumed-x64-thread-s-stack-stay-untouched.patch` | Wine main, commit fede0b891ad5 (Jacek Caban), after 11.23; refitted: a third place with the same line, from our base/0032, changes too; upstream's test change left out | LGPL-2.1-or-later |
| `0151-mgt-server-a-program-that-is-gone-already-may-be-woken-by-its-completion-port.patch` | MGT Launcher, on Wine's server | LGPL-2.1-or-later |
| `0152-mgt-xgameruntime-the-user-s-voice-chat-devices.patch` | MGT Launcher, on the Xbox runtime (xuser.c) of base 0034 | LGPL-2.1-or-later |
| `0153-mgt-mf-no-lock-held-between-the-presentation-clock-and-the-audio-renderer.patch` | MGT Launcher, on Wine's mf | LGPL-2.1-or-later |
| `0154-mgt-xgameruntime-a-result-stays-until-its-callback-has-returned.patch` | MGT Launcher, on the Xbox runtime (xthreading.c, xuser.c) of base 0034 | LGPL-2.1-or-later |
| `0155-mgt-ntdll-a-thread-stopped-in-x64-code-keeps-its-registers-with-CrossArchitecture.patch` | MGT Launcher, on Wine's ntdll and server | LGPL-2.1-or-later |
| `0156-mgt-winemac-only-stretched-screen-modes-name-the-fixed-output.patch` | MGT Launcher, on Wine's Mac driver | LGPL-2.1-or-later |
| `0157-mgt-ntdll-folder-listings-without-the-companion-files-of-macOS.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0158-mgt-win32u-a-virtual-screen-of-1280x800.patch` | MGT Launcher, on Wine's win32u | LGPL-2.1-or-later |
| `0159-mgt-winemac-a-display-named-for-the-program-is-its-main-one.patch` | MGT Launcher, on Wine's Mac driver | LGPL-2.1-or-later |
| `0160-mgt-winemac-the-screen-of-a-virtual-desktop-is-a-Mac-window.patch` | MGT Launcher, on Wine's Mac driver | LGPL-2.1-or-later |
| `0161-mgt-win32u-a-virtual-screen-never-grows-past-its-size.patch` | MGT Launcher, on Wine's win32u | LGPL-2.1-or-later |
| `0162-mgt-ntdll-threads-made-without-loader-start-run-x64-code.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0163-mgt-server-the-signal-for-a-system-APC-is-repeated.patch` | MGT Launcher, on Wine's server | LGPL-2.1-or-later |
| `0164-mgt-ntdll-ARM64EC-a-hooked-exception-receiver-finds-the-stack-of-an-x64-PC.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0165-mgt-ntdll-ARM64EC-ProcessInstrumentationCallback-is-called.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0166-mgt-ntdll-ARM64EC-a-call-into-a-page-that-is-locked.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0167-mgt-win32u-its-functions-are-system-call-stubs-for-x64-code.patch` | MGT Launcher, on Wine's ntdll and win32u | LGPL-2.1-or-later |
| `0168-mgt-ntdll-ARM64EC-a-system-call-leaves-the-memory-below-the-stack-pointer.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0169-mgt-ntdll-ARM64EC-the-way-back-from-a-system-call-and-from-a-refused-one.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0170-mgt-ntdll-ARM64EC-the-trap-flag-around-a-system-call.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0171-mgt-ntdll-the-upper-vector-registers-of-a-thread-that-goes-on.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0172-mgt-ntdll-ProcessUptimeInformation.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0173-mgt-ntdll-a-session-that-is-an-x64-PC-by-variable.patch` | MGT Launcher, on Wine's ntdll and wineboot | LGPL-2.1-or-later |
| `0174-mgt-ntdll-a-woken-thread-lets-the-one-that-woke-it-go-first-by-variable.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0175-mgt-xgameruntime-a-provider-gets-the-process-s-default-queue.patch` | MGT Launcher, on Wine's xgameruntime | LGPL-2.1-or-later |
| `0176-mgt-xgameruntime-a-function-in-a-closed-page-of-a-module-is-code.patch` | MGT Launcher, on Wine's xgameruntime | LGPL-2.1-or-later |
| `0177-mgt-ntdll-the-list-of-exception-handlers-has-a-shared-lock.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0178-mgt-ntdll-the-memory-figures-of-a-process-with-one-question.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0179-mgt-win32u-a-redraw-from-the-desktop-leaves-out-UpdateLayeredWindow.patch` | MGT Launcher, on Wine's win32u and server | LGPL-2.1-or-later |
| `0180-mgt-ntdll-x64-code-gets-a-signed-DLL-file-as-it-is-stored.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0181-mgt-winemac-a-layout-that-is-no-input-method-is-answered-first.patch` | MGT Launcher, on Wine's Mac driver | LGPL-2.1-or-later |
| `0182-main-cryptbase-the-random-buffer-from-the-process-heap.patch` | Wine, commit f47ba3e7 (after 12.0-rc3), unchanged | LGPL-2.1-or-later |
| `0183-mgt-ntdll-a-result-at-an-odd-address-does-not-end-the-thread.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0184-mgt-ntdll-a-fault-in-a-system-call-leaves-the-signal-masks-alone.patch` | MGT Launcher, on Wine's ntdll | LGPL-2.1-or-later |
| `0185-mgt-winemac-the-Metal-HUD-names-the-graphics-driver.patch` | MGT Launcher; that the HUD takes such a line, and the call, are known from DXMT (3Shain, LGPL-2.1-or-later), no code of it | LGPL-2.1-or-later |

Refitted to Wine 12.0-rc3 (2026-12-30): base 0018, 0035; mgt 0005, 0020, 0021, 0031, 0043, 0061, 0074, 0133, 0159, 0160, 0171.
Left out, 12.0-rc3 has them: mgt 0135, 0137 to 0150 (Wine's own commits; tag `archive/wine-11.23`).
