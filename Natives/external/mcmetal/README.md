# mcmetal

iOS build of mcopt's native Metal lib. Taken from the mcopt-Integration fork (`metal/src/main/native`), Apache-2.0, LICENSE and NOTICE are upstream's.

The mod ships a macOS-only libmcmetal.dylib, so `make dep_mcmetal` builds this for iOS and `hooked_dlopen` in main_hook.m gives the mod this one instead.

Only change from the fork is the `TARGET_OS_OSX` bits in mcmetal.m (CADisplayLink instead of CVDisplayLink, no displaySyncEnabled on iOS).

Has to match the mcopt jar's version. For a newer mcopt, copy its native folder over this and redo the mcmetal.m change. main_hook.m refuses the bundled lib if the jar's lib has a symbol this one lacks, so a stale copy shows up in the log instead of as a crash.
