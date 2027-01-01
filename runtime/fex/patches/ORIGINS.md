# Patch origins: FEX

Patches for FEX (https://github.com/FEX-Emu/FEX), applied to FEX main at 77f8921 (2026-12-30) in the order of `runtime/fex/series/arm64`: `base/` first, then `mgt/`. Each patch keeps the licence shown; FEX is MIT.

Sources named below:

- MetalSharp-Wine (MetalSharp): https://github.com/metalsharp/MetalSharp-Wine
- Highball (highball-engine, Gauthier Piarrette and contributors): https://github.com/gauthierpiarrette/highball-engine

Highball's NOTICE gives its FEX patches FEX's licence. There is no base 0031. "Our former FEX NNNN" is the patch's number in MGT Launcher's earlier FEX series.

## `base/`

| Patch | Origin | Licence |
|---|---|---|
| `0001-Floating-point-exceptions-unmasked-SSE-and-x87-excep.patch` | Highball (FEX patch 0001) | MIT |
| `0002-ARM64EC-raise-the-guest-divide-error-DE-for-DIV-and-.patch` | Highball (FEX patch 0002) | MIT |
| `0003-ARM64EC-carry-the-x64-state-the-ARM64-context-has-no.patch` | Highball (FEX patch 0003) | MIT |
| `0004-Keep-FEX-s-own-C-code-out-of-the-guest-s-MXCSR-statu.patch` | Highball (FEX patch 0004) | MIT |
| `0005-REP-MOVS-STOS-a-fault-part-way-through-resumes-at-th.patch` | Highball (FEX patch 0005) | MIT |
| `0006-ARM64EC-export-GetX87State-for-ntdll.patch` | Highball (FEX patch 0006) | MIT |
| `0007-Keep-MXCSR.DAZ-in-FPCR-bit-19-as-well.patch` | Highball (FEX patch 0007) | MIT |
| `0008-x87-FUCOM-and-FUCOMI-raise-invalid-only-for-a-signal.patch` | Highball (FEX patch 0008) | MIT |
| `0009-ARM64EC-one-MXCSR-for-x64-code-and-the-native-CRT.patch` | Highball (FEX patch 0009) | MIT |
| `0010-x87-exact-FPREM-and-FPREM1-with-quotient-bits-and-pa.patch` | Highball (FEX patch 0010) | MIT |
| `0011-FXSAVE-and-XSAVE-report-MXCSR_MASK-0xFFFF.patch` | Highball (FEX patch 0011) | MIT |
| `0012-Skip-FPCR-writes-that-change-nothing.patch` | Highball (FEX patch 0012) | MIT |
| `0013-SMC-recompile-a-block-whose-guest-code-changed-befor.patch` | Highball (FEX patch 0013) | MIT |
| `0014-WoW64-resume-an-interrupted-REP-MOVS-STOS-where-it-s.patch` | Highball (FEX patch 0014) | MIT |
| `0015-WoW64-MXCSR-and-the-x87-status-word-through-the-32-b.patch` | Highball (FEX patch 0015) | MIT |
| `0016-EFLAGS-in-contexts-the-architectural-bits-only.patch` | Highball (FEX patch 0016) | MIT |
| `0017-x86-debug-registers-DR0-DR3-DR6-and-DR7-per-thread-i.patch` | Highball (FEX patch 0017) | MIT |
| `0018-macOS-hardware-TSO-in-every-thread.patch` | Highball (FEX patch 0018) | MIT |
| `0019-ARM64EC-replay-a-guest-store-into-the-data-of-a-page.patch` | Highball (FEX patch 0019) | MIT |
| `0020-Keep-translations-a-write-fault-invalidates-and-put-.patch` | Highball (FEX patch 0020) | MIT |
| `0021-smc-precise-and-smc-retire-opt-in-with-diagnosis-swi.patch` | Highball (FEX patch 0021) | MIT |
| `0022-ARM64EC-GuestProtection-the-page-protection-a-progra.patch` | Highball (FEX patch 0022) | MIT |
| `0023-ARM64EC-opt-in-code-rewriting-and-lock-contention-work.patch` | Highball (FEX patch 0023) | MIT |
| `0024-ARM64EC-remove-stale-writable-code-intervals.patch` | Highball (FEX patch 0024) | MIT |
| `0025-ARM64EC-disable-callbacks-during-code-invalidation.patch` | Highball (FEX patch 0025) | MIT |
| `0026-JIT-handle-empty-code-validation.patch` | Highball (FEX patch 0026) | MIT |
| `0027-ARM64EC-restore-dispatch-slot-page-protections.patch` | Highball (FEX patch 0027) | MIT |
| `0028-ARM64EC-report-guest-protection-range-boundaries.patch` | Highball (FEX patch 0028) | MIT |
| `0029-ARM64EC-preserve-copy-on-write-code-protections.patch` | Highball (FEX patch 0029) | MIT |
| `0030-ARM64EC-align-image-executable-intervals.patch` | Highball (FEX patch 0030) | MIT |
| `0032-ARM64EC-advance-misaligned-native-stack-arguments.patch` | Highball (FEX patch 0032) | MIT |
| `0033-ARM64EC-opt-in-switches-for-programs-that-rewrite-their-code.patch` | Highball (FEX patch 0033) | MIT |
| `0034-macOS-MAP_JIT-write-toggle-for-unaligned-backpatching.patch` | Highball (FEX patch 0034, by Inesh Dey) | MIT |

## `mgt/`

| Patch | Origin | Licence |
|---|---|---|
| `0000-private-code-buffers-per-thread.patch` | Highball (the part of its FEX patch 0017 that 0033 needs, split out by MGT Launcher) | MIT |
| `0001-main-FEX-0028-the-TSC-s-frequency-in-CPUID-leaf-0x16.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0028); refitted by MGT Launcher | MIT |
| `0002-main-FEX-0032-zeroed-hypervisor-CPUID-leaves-when-th.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0032); refitted by MGT Launcher | MIT |
| `0003-main-FEX-0031-x86-s-real-results-for-flags-the-ISA-l.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0031); refitted by MGT Launcher | MIT |
| `0004-main-FEX-0034-poll-the-suspend-doorbell-at-condition.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0034) | MIT |
| `0005-main-FEX-0003-OpcodeDispatcher-Don-t-update-RSP-befo.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0003) | MIT |
| `0006-main-FEX-0005-Windows-Ignore-termination-of-threads-.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0005) | MIT |
| `0007-main-FEX-0029-Windows-Size-the-call-ret-stack-guards.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0029) | MIT |
| `0009-main-FEX-0023-the-file-read-half-open-write-protecte.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0023); refitted by MGT Launcher | MIT |
| `0010-main-FEX-0004-the-StoreDF-half-the-direction-flag-is.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0004); refitted by MGT Launcher | MIT |
| `0011-main-FEX-0025-check-code-that-another-view-of-its-da.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0025) | MIT |
| `0012-main-FEX-0026-FEXCore-Compile-per-instruction-code-c.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0026) | MIT |
| `0013-main-FEX-0007-Windows-WOW64-Map-ROSETTA_X87_PATH-to-.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0007) | MIT |
| `0014-main-FEX-0021-Windows-WOW64-Reduced-precision-x87-by.patch` | MetalSharp (MetalSharp-Wine's FEX patches; our former FEX 0021) | MIT |
| `0015-FEX-read-Highball-s-switches-as-MGT_-first-HB_-as-th.patch` | MGT Launcher (mentions Highball: its switch names) | MIT |
| `0016-mgt-FEXCore-one-L2-cache-size-in-CPUID.patch` | MGT Launcher | MIT |
| `0017-protected-code-built-in-one-switch.patch` | MGT Launcher | MIT |
| `0019-inline-checks-from-the-decoded-bytes.patch` | MGT Launcher | MIT |
| `0021-inline-units-test-a-store-s-address-before-the-byte-check.patch` | MGT Launcher | MIT |
| `0022-MinGW-built-without-preserve_all.patch` | MGT Launcher | MIT |
| `0023-mgt-one-processor-report-for-FEX-and-CrossArchitecture.patch` | MGT Launcher | MIT |
| `0024-mgt-the-place-of-a-divide-error-with-the-divisor-in-a-register.patch` | MGT Launcher | MIT |
| `0025-mgt-0019-the-decoded-byte-copy-finds-its-bytes-through-an-index.patch` | MGT Launcher | MIT |
| `0026-code-buffers-stay-MAP_JIT-without-the-protected-code-switch.patch` | MGT Launcher | MIT |
| `0027-OpcodeDispatcher-FS-GS-selector-loads-and-32-bit-address-size-MOVS-STOS.patch` | MGT Launcher; after FEX-D2 e7d5550607 (MIT), written for this tree | MIT |
| `0028-mgt-Battle.net-s-FEX-has-the-protected-code-settings-off-by-default.patch` | MGT Launcher | MIT |
| `0029-mgt-diagnosis-files-in-a-chosen-folder-an-events-file-and-the-block-map.patch` | MGT Launcher | MIT |
| `0030-mgt-Battle.net-s-FEX-keeps-debug-register-values-and-arms-no-breakpoint.patch` | MGT Launcher | MIT |
| `0031-Frontend-a-block-split-at-a-jump-target-keeps-its-code-check.patch` | MGT Launcher | MIT |
| `0032-mgt-diagnosis-counters-of-translations-and-what-threw-them-away.patch` | MGT Launcher | MIT |
| `0033-mgt-code-in-shared-section-views-one-check-per-block-or-watched-writes.patch` | MGT Launcher | MIT |
| `0034-64-bit-mode-FS-and-GS-selectors-read-as-on-Windows.patch` | MGT Launcher | MIT |
| `0035-mgt-a-read-or-execute-fault-does-not-take-the-thread-list-lock-diagnosis.patch` | MGT Launcher | MIT |
| `0036-mgt-a-translation-gives-the-code-lock-back-before-the-program-s-handlers-run-diagnosis.patch` | MGT Launcher | MIT |
| `0037-mgt-a-block-checked-at-its-start-ends-after-an-instruction-that-stores.patch` | MGT Launcher | MIT |
| `0038-mgt-a-block-ends-before-code-that-cannot-be-read.patch` | MGT Launcher | MIT |
| `0039-mgt-diagnosis-which-code-checks-fail-and-with-what-bytes.patch` | MGT Launcher | MIT |
| `0040-mgt-a-block-that-ends-in-code-that-cannot-be-read-is-checked-before-every-instruction.patch` | MGT Launcher | MIT |
| `0041-mgt-a-block-checked-at-its-start-ends-after-a-store-only-when-asked.patch` | MGT Launcher | MIT |
| `0042-mgt-a-translation-started-again-asks-again-which-memory-is-code.patch` | MGT Launcher | MIT |
| `0043-mgt-Battle.net-s-FEX-one-check-per-block-blocks-of-250-instructions-strict-split-locks-by-default.patch` | MGT Launcher | MIT |
| `0044-mgt-one-FEX-Battle.net-s-defaults-behind-MGT_BATTLENET_WINE.patch` | MGT Launcher | MIT |
| `0045-mgt-a-write-fault-waits-on-the-thread-list-lock-itself.patch` | MGT Launcher | MIT |
| `0046-mgt-a-new-code-buffer-is-taken-before-the-old-one-s-lookup-cache-lock.patch` | MGT Launcher | MIT |
| `0047-mgt-the-size-of-a-thread-s-own-code-buffer-by-variable.patch` | MGT Launcher | MIT |
| `0048-mgt-a-thread-with-a-code-buffer-of-its-own-keeps-its-translations.patch` | MGT Launcher | MIT |
| `0049-mgt-a-thread-s-own-code-buffer-grows-when-it-is-full.patch` | MGT Launcher | MIT |
| `0050-mgt-a-thread-s-own-code-buffer-takes-what-is-left.patch` | MGT Launcher | MIT |
| `0051-mgt-the-longest-translation-of-writable-code-by-variable.patch` | MGT Launcher | MIT |
| `0052-mgt-the-second-lookup-table-while-other-threads-drop-code.patch` | MGT Launcher | MIT |
| `0053-mgt-a-translation-keeps-its-decoded-instructions-until-it-is-done.patch` | MGT Launcher | MIT |
| `0054-mgt-the-size-of-the-second-lookup-table-by-variable.patch` | MGT Launcher | MIT |
| `0055-mgt-the-name-of-a-mapped-file-without-the-program-s-heap.patch` | MGT Launcher | MIT |
| `0056-mgt-a-single-step-does-not-end-at-a-kept-translation.patch` | MGT Launcher | MIT |
| `0057-mgt-an-instruction-cut-by-a-closed-page-is-not-kept.patch` | MGT Launcher | MIT |
| `0058-mgt-int-2d-debug-services-without-a-debugger.patch` | MGT Launcher | MIT |
| `0059-mgt-an-opcode-cut-by-a-closed-page-faults-there.patch` | MGT Launcher | MIT |
| `0060-mgt-the-carry-at-a-fault-and-results-before-the-carry.patch` | MGT Launcher | MIT |
| `0061-mgt-a-code-check-that-faults-names-its-own-instruction.patch` | MGT Launcher | MIT |
| `0062-mgt-a-code-check-that-faults-is-an-execute-fault.patch` | MGT Launcher | MIT |
| `0063-mgt-a-full-code-store-is-replaced-once.patch` | MGT Launcher | MIT |
| `0064-mgt-the-shared-code-store-grows-by-variable.patch` | MGT Launcher | MIT |
| `0065-mgt-watched-views-two-writers-and-the-program-s-own-protection.patch` | MGT Launcher | MIT |
| `0066-mgt-watched-views-one-step-for-protection-and-bookkeeping.patch` | MGT Launcher | MIT |
| `0067-mgt-a-code-check-names-the-instruction-s-own-address.patch` | MGT Launcher | MIT |
| `0068-mgt-wow64-a-thread-with-the-thread-lock-is-not-paused-there.patch` | MGT Launcher; the fault and the way to fix it: FEX 74270a77e, Ryan Houdek | MIT |

Refitted to FEX main 77f8921 (2026-12-30): base 0001, 0017, 0026, 0033; mgt 0001, 0002, 0009, 0023, 0035, 0048, 0058, 0062, 0067, 0068.
Left out, FEX has them: mgt 0018 (cache type register), 0020 (processor count); tag `archive/wine-11.23`.
