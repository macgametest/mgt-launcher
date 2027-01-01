Patches for the id Tech KosmicKrisp (the regular "KosmicKrisp" choice), applied in order by
scripts/build_kosmickrisp_idtech.sh on stock Mesa. Private to MGT Launcher; never sent to Mesa. Mesa's AGENTS.md asks
AI agents not to write comments in Mesa code, so the patches carry code only and the reasons are here.

0001-advertise-depthBounds-fillModeNonSolid.patch (Mesa 26.3.1, 2026-11-19)
  Wolfenstein II and Wolfenstein: Youngblood enable depthBounds and fillModeNonSolid without querying them; on stock
  26.3.1 vkCreateDevice fails with VK_ERROR_FEATURE_NOT_PRESENT (runs on an M5 Pro). Both are advertised on every
  Mac. fillModeNonSolid is advertised only (LINE draws stay filled). depthBounds is applied only where Metal supports
  it (Apple GPU family 10+): kk_cmd_draw.c tests the GPU family instead of the advertised feature, so older Macs never
  get the Metal depth-bounds call. Same idea as the wolf2-test patch of Mesa 26.2.4 (previous-26.2.4/).

0002-invariant-vertex-position.patch (Mesa 26.3.1, 2026-11-19)
  Wolfenstein II: walls and floors flicker. id Tech draws a depth pre-pass and then the main pass with an EQUAL depth
  test; both must compute bit-identical vertex positions. The vertex shader's position output is declared
  [[position, invariant]] and libraries are compiled with MTLCompileOptions.preserveInvariance (Metal ignores the
  invariant mark without it). Always on, as in the wolf2-test patch of Mesa 26.2.4 (where it was on by default behind
  a switch).

0003-uniform-buffer-alignment-16.patch (Mesa 26.3.1, 2026-11-20)
  Wolfenstein: Youngblood stopped after the intro screens with "Failed to allocate video memory" although no driver
  call failed. The game builds one uniform+storage buffer of 294,912 entries and rounds each entry up to the reported
  minUniformBufferOffsetAlignment: 64 here gave 128 bytes per entry and a 36 MiB buffer, which does not fit the
  game's own 32 MiB memory block; with 16 (what MoltenVK reports on the same Mac) an entry is 112 bytes, the buffer
  31.5 MiB, and it fits. KK_MIN_UBO_ALIGNMENT goes from 64 to 16: the reported minUniformBufferOffsetAlignment and
  robustUniformBufferAccessSizeAlignment, the alignment the shader compiler assumes for uniform buffers, and the
  alignment of the pushed descriptor data. 64 is the value of the NVIDIA driver this code derives from
  (NVK_MIN_UBO_ALIGNMENT); nothing in KosmicKrisp needs it: uniform and storage buffers are read the same way (packed
  loads from a 64-bit address) and storage buffers already use 16. Found with the logging layer
  (a small Vulkan layer of ours) on both drivers and proven with its MGT_VKLOG_MIN_UBO_ALIGN=16
  trial. nonCoherentAtomSize stays 64.

0004-fixed-cache-value-and-ids.patch (Mesa 26.3.3, 2026-12-23)
  Saved shaders outlive an update. Stock takes the shader cache value from the build's own id, so every rebuild threw
  every game's saved shaders away. Fixed values instead, in kk_instance.h:
  - KK_MGT_CACHE_VERSION: the shader caches and the layout of tiled images. Change it when compiled shaders or their
    format can differ; build.sh stops until cache-decision.txt says "keep" or "raise" for what it is made from.
  - KK_MGT_DRIVER_UUID, KK_MGT_DEVICE_UUID, KK_MGT_DRIVER_VERSION: what games see as the driver, the GPU and the version
    number; a game may keep its own cache by them. Stock's device id is Metal's registry id, which macOS gives out anew
    at each start of the Mac. They are not changed by an update; driverInfo still names the real Mesa version.
