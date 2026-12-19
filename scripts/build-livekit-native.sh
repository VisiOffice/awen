#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "[awen] Building optional native LiveKit WebRTC bridge (packages/livekit-native)..."
cargo build --release --manifest-path packages/livekit-native/Cargo.toml

mkdir -p build
case "$(uname -s)" in
  Darwin)
    cp -f packages/livekit-native/target/release/libawen_livekit.dylib build/libawen_livekit.dylib
    ls -lh build/libawen_livekit.dylib
    ;;
  MINGW*|MSYS*|CYGWIN*)
    cp -f packages/livekit-native/target/release/awen_livekit.dll build/awen_livekit.dll
    ls -lh build/awen_livekit.dll
    ;;
  *)
    cp -f packages/livekit-native/target/release/libawen_livekit.so build/libawen_livekit.so
    ls -lh build/libawen_livekit.so
    ;;
esac
echo "[awen] Ready: Awen Desktop will auto-load the native LiveKit bridge from build/."
