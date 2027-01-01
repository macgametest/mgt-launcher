Not applied since Mesa 26.3.1 (2026-11-19): both hit KosmicKrisp's reworked command-buffer code (0002: 4 of 5 hunks
fail, 0003: 13 of 18). 26.3 now reuses Metal command buffers and allocators per command pool, which may cover what
0003 fixed (memory footprint growing with one Metal command buffer per encoder). The DXVK
driver is built without them; if a DXVK game's footprint grows again, port 0003 (and 0002's counters to measure it).
