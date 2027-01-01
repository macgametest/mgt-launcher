KosmicKrisp (Detroit): the patches of the Detroit-only driver. Built by scripts/build_kosmickrisp_detroit.sh into
vulkan/kosmickrisp-detroit/ (own source and build folder, work/kosmickrisp-detroit). Background and
measurements: the notes below.

0001-0003  Copies of the id Tech patches as they were on 2026-11-20 (vulkan/kosmickrisp/patches/README.txt explains
           them). Copies on purpose: a later change to the id Tech patches must not change this driver.

0101-detroit-store.patch
  Everything is off unless KK_DETROIT_STORE is set, except the fixed cache id.
  - Store (KK_DETROIT_STORE=<folder>): the driver keeps compiled Metal results per game, outside macOS's own Metal
    cache, which stops at about 1.1 GB for all games of one program together.
      <folder>/msl/xx/<key>.z          shader text, zlib (key = SHA-256 of a tag, the language version and the text)
      <folder>/lib/xx/<key>.metallib   the library made by Xcode's offline compiler; written only with
                                       KK_DETROIT_BUILD=1 (the offline builder), never while a game runs
      <folder>/archives/*.mtl4a        Metal 4 archives of finished pipelines; written with KK_DETROIT_BUILD=1 when the
                                       device is destroyed, opened otherwise and asked first for every pipeline
    Without the offline compiler the libraries are compiled from the text as before and the archive still works, as
    long as it was recorded the same way (an archive recorded from offline libraries only partly matches libraries
    compiled from text: 13 of 23 pipelines in the test).
    KK_DETROIT_STATS=1 prints counts and times when the device is destroyed.
  - The pipeline cache handed to the game holds a 64-character key per shader text instead of the text. With the text
    in it Detroit's cache grew to 14.4 GB (56 GB process, 6-21 s per save, and the game writes only the low 32 bits
    of the size, so it saved the first 1.55 GB). The text is dropped from memory once the pipeline exists.
  - The preprocessed shaders (Mesa's second kind of cache entry, 2.2 GB for Detroit) are left out of the cache data
    handed to the game when the store is on, so that data is about 20 MB. Found in the first game trial (2026-11-20):
    with 2.2 GB the game stopped at 98% after its shader step, its cache file open and empty; a size of 2 GB or more
    does not fit the signed 32-bit number the game most likely uses. (14.4 GB "worked" before only because the game
    keeps the low 32 bits, 1.55 GB.) They must be skipped before anything is written for them: skipping inside their
    serialize step made the fixed-size answer incomplete (VK_INCOMPLETE).
  - A size-only vkGetPipelineCacheData for an unchanged cache is answered from the last answer (the game asks about
    45 times a second; walking the cache took 3.6 ms each time).
  - Fixed pipelineCacheUUID ("MGT KosmicKrisp (Detroit) cache 1") instead of the build's id: a rebuild no longer makes
    the game throw its cache away. Raise the number when a patch changes what goes into the cache.
  - MGT_KK_VENDOR_ID, MGT_KK_DRIVER_INFO, MGT_KK_DRIVER_ID: what the game is told about the GPU's maker and driver.
    Detroit shows a "not officially supported" box unless it sees NVIDIA (0x10de, info text a number >= 445.87) or
    AMD (0x1002, driverVersion >= 2.0.137).
  Tested without the game by app/detroit/detroit_build --like-game (caches used the way the game's shader step uses
  them): 18 caches merged, size 19,732,833 bytes, the whole cache fetched in 0.018 s with VK_SUCCESS, a new cache
  made from that data, 6,000 pipelines created again from it in 1.7 s.
  Tested with a game-free pipeline test on the M5 Pro: store built (7 texts, 7 offline libraries, 1 archive),
  read back in a new process: every library from file, 23 of 23 pipelines from the archive, nothing compiled; the
  game-side cache data 8,993 bytes instead of 61,594.

0102-detroit-perf.patch
  For finding what limits the frame rate. Both parts are off unless asked for.
  - Counters (KK_DETROIT_PERF=1, or =<folder>): every 5 s (KK_DETROIT_PERF_SECONDS) one line of counts to
    Logs/kkperf-<time>-<pid>.tsv: frames shown, command buffers, render passes begun and how many of them not over
    the whole image, Metal render passes started and why one was ended and started again (a compute step, a barrier,
    a changed attachment map), per attachment what the game asked for and what Metal was told (loads, stores, the
    forced ones, pixels), draws, dispatches, barriers, buffer maps and unmaps. Read with a script
    of ours that explains every counter. Cost when off: one test of a flag per count.
  - Plain buffer mapping (MGT_KK_PLAIN_MAP=1): a vkMapMemory without a placed address returns Metal's own pointer and
    the matching unmap does nothing. Stock makes a new mapping of the whole block at every map (mach_vm_remap) and
    removes it at every unmap, to support the placed-map extension's "unmap and keep reserved"; Detroit maps and
    unmaps all the time and its drawing thread lost a third of its time there. With the switch on, an unmap with
    the reserve flag of a plain mapping reserves nothing (64-bit Wine does not ask for that).
  Tested without the game, by a pass test (a whole-image pass, a part-image pass, a copy, 50 maps per
  frame; counters off, on, on with plain mapping): image and data right in all three, counts as expected (per
  frame 2 passes, 1 not whole, 1 forced load, 1 clear by drawing, 2 stores). 400,000 map/unmap pairs of a 256 KB
  buffer: 0.76 s stock, 0.12 s plain.

  (kk_perf.c and kk_perf.h, the two new files, stand at the end of this patch whole and in their final form,
  with what 0103 and 0104 added to them: the patch script left new files out until that was noticed.)

0103-detroit-barrier-batch.patch
  One bounded trial (2026-11-20). Both switches are off
  unless set; with them off the driver does what it did before.
  - Lighter barrier (MGT_KK_LIGHT_BARRIER=1): stock ends every encoder with "everything after waits for everything
    before" (its own note: "probably overkill"). With the switch, after a render pass the vertex stages of later
    passes no longer wait for this pass's fragment stage; fragment, compute and copy work still wait for it, and
    everything still waits after a compute encoder. Risk: a vertex shader that reads an image an earlier pass drew
    could see it too early (wrong or flickering geometry). Remove the variable if rendering is wrong.
  - Submits held back (MGT_KK_BATCH_SUBMIT=<n>, 2..64): Detroit calls vkQueueSubmit 57-69 times per frame with one
    command buffer each, and stock hands each to Metal on its own (the Metal 4 submission thread was half busy
    with that). With the switch, command buffers are collected and handed over together, and the fences and
    semaphores of those submits are signalled right after them. They are handed over when n are collected, when
    a submit waits for something, at the frame's present, when anyone waits for or asks about a fence or
    semaphore, and before a held command buffer is reset or destroyed. A signal later than strictly possible is
    allowed; a wait never sees less than before. Cost: the GPU starts on the held work a little later.
  - New counters: commit_calls (hand-overs to Metal; cmd_commits is command buffers), submit_waits, submit_signals,
    flush_wait / flush_sync / flush_present / flush_cap / flush_reset (why a hand-over happened).
  Tested without the game, by the pass test (now three command buffers and three submits per frame,
  a fence only on the last): PASS four ways; with n=8, 60 command buffers went over in 20 hand-overs, each set off
  by the fence wait. No native test with real draws exists here, so the game run is the rendering test.

0104-detroit-defaults-vertex-subgroups.patch
  What the trials of 2026-11-20 settled becomes how this driver behaves; the variables stay as off switches.
  - On by default: the lighter barrier (MGT_KK_LIGHT_BARRIER=0 turns it off) and plain buffer mapping
    (MGT_KK_PLAIN_MAP=0). Holding submits back stays off unless MGT_KK_BATCH_SUBMIT=<n> is set (one run: no gain).
  - The game is told an NVIDIA GPU by default (vendor 0x10de, driver info "472.12", driver id 4), so its "not
    officially supported" box does not come up. MGT_KK_VENDOR_ID / MGT_KK_DRIVER_INFO / MGT_KK_DRIVER_ID still
    say otherwise (0x106b for Apple).
  - The store is found by itself: with KK_DETROIT_STORE not set, a folder MGT-KosmicKrisp-Store.noindex in the
    game's working folder is used when it is there. KK_DETROIT_STORE=0 turns the store off.
  - Subgroup operations in vertex shaders. The game uses them there (subgroupBroadcastFirst on the instance index,
    a subgroup maximum); the driver says, rightly for Metal, that it supports them in fragment and compute
    shaders only, and wrote Metal code that Metal refuses ("invalid 'thread_index_in_simdgroup' attribute for
    input declaration in a vertex function"): 54 vertex shaders, 92 library creations, the same number of
    pipelines refused in every build so far. Now, in a stage that is not fragment or compute, every invocation
    is its own subgroup of one: size 1, invocation 0, a broadcast or reduction is the value itself, a ballot is
    bit 0. Vulkan leaves the result open for a stage the driver does not list; one-member subgroups are a result
    every such shader has to be right for.
  - Cache id raised to "MGT KosmicKrisp (Detroit) cache 2": caches saved before hold the refused shaders' entries.
  Tested: the pass test PASS four ways; one build slice that had 19 refused pipelines rebuilt in a
  scratch store; app/detroit/detroit_install.sh on a scratch
  game folder (900 pipelines in three processes, cache parts joined, 0 refused; a second run 1 s).

0105-detroit-store-pack.patch
  The store's small files as one file (indexing, faster access, easy to copy and manage). Read path only.
  - <store>/store.pack (made by app/detroit/detroit_pack.py, whose head describes the format: a 32-byte head, the
    data, an index of 56-byte entries sorted by the 32-byte key). The driver maps it once and finds a text or a
    library by binary search; a library is handed to Metal straight from the mapped file. A key the pack does not
    hold falls back to the loose files as before (<store>/msl, <store>/lib), which is also where a game writes a
    text it meets for the first time; the next pack run takes those in.
  - The msl and lib folders are no longer made at start, only when something is written to them.
  - The archives of finished pipelines stay files of their own (<store>/archives/*.mtl4a, one per build process):
    Metal opens an archive by path, and there is no call or tool that joins archives (metal-pack does something
    else). So the store is store.pack plus 11 archive files, not one file.
  - The statistics line now counts "libraries from the pack".
  Tested: scratch store read back before and after packing (1,800 libraries, 913 pipelines from the archives, nothing
  compiled, 0 refused, both times); the real store packed (58,518 files -> 35; 29,333 entries, 1,458 MB, 13 s, every
  entry read back) and 12,000 pipelines read back with the installed driver: 24,000 libraries from the pack in
  3.5 s summed over the threads (0.15 ms each; 0.67 ms each from loose files), 0 compiled, 0 refused.

0106-detroit-no-switches.patch
  The driver is for one game, so how it behaves is built in and only the place of its store
  stays a parameter. Gone: MGT_KK_PLAIN_MAP, MGT_KK_LIGHT_BARRIER, MGT_KK_BATCH_SUBMIT (plain mapping and the
  lighter barrier are on, held-back submits are off; the code for holding back stays, unused) and MGT_KK_VENDOR_ID,
  MGT_KK_DRIVER_INFO, MGT_KK_DRIVER_ID (NVIDIA, "472.12", the NVIDIA driver id). Kept: KK_DETROIT_STORE (the store's
  place; without it the folder next to the game), and what tools and measurements need: KK_DETROIT_BUILD (the
  offline builder), KK_DETROIT_STATS, KK_DETROIT_PERF and KK_DETROIT_PERF_SECONDS.
  Tested: the pass test PASS (its counter file says plain_map=1 light_barrier=1 batch_submit=0).

To change the driver: work in work/kosmickrisp-detroit/mesa-<version> with DEV=1 builds, then
scripts/make_kosmickrisp_detroit_patch.sh <patch name>, then a normal build to check that the patches apply.

Mesa asks that changes written with an AI tool are labelled and not sent to the project by the tool. These patches
were written with one (Generated-by: LLM) and are local to MGT Launcher; nothing here was or is to be sent upstream
as it is.

0107-detroit-graphics-folder.patch
  The store's folder without a variable is MGT-Graphics/kosmickrisp-detroit in the game's folder (was
  MGT-Kosmickrisp-Store.noindex); MGT_GRAPHICS_DIR is the one override for both Detroit drivers (KK_DETROIT_STORE still
  read). The cache-data check (vk_pipeline_cache_object_left_out) follows whether the store is in use, not the
  variable: without it the game's cache file would carry the preprocessed shaders again (2.2 GB) and the game stops
  at 98%.

0108-detroit-metalfx.patch
  MetalFX's spatial scaler on the finished picture, off unless MGT_KK_METALFX=<factor above 1, up to 3> is set.
  - The game draws at the resolution it chose. The drawables are that size times the factor, and at every frame the
    scaler (Metal 4, encoded in the window system's own copy to the drawable) enlarges the game's picture into a
    private texture (MetalFX refuses any other), which is then copied to the drawable as before. One scaler per
    swapchain image. The size the game is told does not change.
  - Colour: 8-bit and 10-bit (HDR10) with MetalFX's perceptual mode, 16-bit float with its HDR mode.
  - What cannot be scaled (size, format, no MetalFX) leaves the swapchain as it is without the variable and says so. On
    or off is one line in the program's output, "[MetalFX] ...", with the sizes and the window layer's size and scale.
  - Without the variable nothing changes; MetalFX is not linked, only loaded when it is asked for.
  - Nothing that makes shaders or cache data is touched: the cache id stays "cache 2".
  - One line is Mesa's own fix (bd583379, Mehmet Oguz Derin, MIT): the swapchain images' "read" usage also in usage2,
    which Metal wants for a picture that is read (stock leaves it out). The rest of that change is not in.
  Tested without a game: off, 1.5, 1.7, 2 and 3 times, in four formats, moving pictures
  read back from the drawable, Metal's own checks on; off is the same, bit for bit, as the driver before.

0109-detroit-fixed-device-id.patch
  The device id (VkPhysicalDeviceIDProperties.deviceUUID) is one fixed value. Stock reports the GPU's registry id, which
  macOS gives out anew at each start of the Mac. Detroit writes it into its pipeline cache file and compares it at the
  next start: after a restart of the Mac the prepared file was thrown away and the game compiled every shader again. The
  value is the one the prepared files of 2026-11-21 carry, so they are good again without a new build.
  A test compares all 316 bytes the game checks with a prepared file.

0110-detroit-mapped-archives.patch
  The prepared pipeline archives stay mapped files. Metal opens an archive with "map if safe", and macOS then loads a
  file of an external disk into memory whole: with the game on such a disk the 13 archives took 4.7 GB for as long as
  it ran. While the driver opens them, the request is made to say "always map", as store.pack is read already.
  Detroit's main menu, game on an external disk: 9.2 GB before, 4.5 GB after, the same frame rate. With the game on an
  internal disk the archives were mapped before too. Nothing that makes shaders or cache data is touched: the cache id
  stays "cache 2".

0111-detroit-lighter-shaders.patch
  Lighter shaders. Stock KosmicKrisp writes three things into nearly every pixel shader that MoltenVK does not:
  - a size check at each buffer read (about 160 a shader), because the game asks for robustBufferAccess: gone;
  - the barycentric trick that keeps Metal from merging triangles: gone;
  - strict-math blocks and NaN tests around comparisons (about 160 a shader): gone.
  The driver's own helper shaders, made when it is built, stay as they were.
  Detroit's main menu, 1920x1080 window at Resolution Scale 2.0, M5 Pro: 35.1 ms of GPU time before, 23.0 after (MoltenVK
  (Detroit) 21.5). In a chapter, 2560x1440: 13.3 ms, the same as MoltenVK (Detroit). Most of it comes from the size checks.
  A read past the end of a buffer is no longer turned into 0, as on MoltenVK.
  The shader texts change, so the graphics are prepared once more (a number in the shader keys keeps the older ones from
  being taken). The cache id stays "cache 2": the launcher takes an older preparation for a finished one, so it has to be
  started by hand where one is there.
