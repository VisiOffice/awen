# `packages/livekit-native` (`libawen_livekit`)

Optional dynamically-loaded C-ABI wrapper around the official [`livekit`](https://crates.io/crates/livekit) Rust WebRTC SDK for **Awen Desktop** (#37).

## Why a dynamically-loaded sidecar?
- Keeps the core `awen-desktop` binary lean (~5–10 MB) with zero link-time WebRTC dependency.
- `apps/desktop/sync_media.odin` loads `libawen_livekit.so` / `libawen_livekit.dylib` / `awen_livekit.dll` lazily via `core:dynlib` only when you join a Sync (override path with `AWEN_LIVEKIT_LIB`, or strip the loader completely at compile time with `-define:AWEN_LIVEKIT=false`).
- If the library is not present alongside `awen-desktop`, clicking **Sync** still opens the full in-app Sync panel (live `jam.transcript` stream, manual transcript note submission, participant list) with a 1-click **Browser ↗** fallback button.

## Build
```bash
bash scripts/build-livekit-native.sh
```
This compiles `packages/livekit-native` in release mode and copies `libawen_livekit.{so,dylib,dll}` into `build/`.
