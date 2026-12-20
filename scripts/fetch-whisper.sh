#!/bin/bash
# Fetches whisper.cpp at the release Murmur is tested against and builds the
# static libraries build.sh links. Needs git, cmake and the Xcode command line
# tools. Takes a few minutes the first time.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$ROOT/vendor/whisper.cpp"
TAG="v1.9.2"
COMMIT="306c88f4d1286aec1bf96e544632897886af5501"

if [ ! -d "$DEST/.git" ]; then
  mkdir -p "$ROOT/vendor"
  git clone --depth 1 --branch "$TAG" https://github.com/ggml-org/whisper.cpp.git "$DEST"
fi

HEAD_COMMIT="$(git -C "$DEST" rev-parse HEAD)"
if [ "$HEAD_COMMIT" != "$COMMIT" ]; then
  echo "vendor/whisper.cpp is at $HEAD_COMMIT, expected $COMMIT ($TAG)."
  echo "Remove vendor/whisper.cpp and run this again, or build against it at your own risk."
  exit 1
fi

cmake -S "$DEST" -B "$DEST/build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF \
  -DGGML_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DWHISPER_BUILD_TESTS=OFF \
  -DWHISPER_BUILD_EXAMPLES=OFF \
  -DWHISPER_BUILD_SERVER=OFF
cmake --build "$DEST/build" -j

echo
echo "whisper.cpp $TAG is built. Next: ./build.sh"
