#!/bin/bash
# Runs both suites: the formatter rules (fast, no model) and the audio pipeline
# (needs the model and a WAV).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WHISPER="$ROOT/vendor/whisper.cpp"
BUILD="$WHISPER/build"
OUT="${TMPDIR:-/tmp}"

# Keep test chatter out of the log the app's own history is read from.
export MURMUR_LOG_FILE="${MURMUR_LOG_FILE:-$OUT/murmur-tests.log}"
# The decode checks need a model. A copy in ./models wins, so a checkout can be
# tested before the app has ever downloaded one.
if [ -z "${MURMUR_MODEL:-}" ] && [ -f "$ROOT/models/ggml-large-v3-turbo.bin" ]; then
  export MURMUR_MODEL="$ROOT/models/ggml-large-v3-turbo.bin"
fi

LIBS=(
  "$BUILD/src/libwhisper.a"
  "$BUILD/src/libparakeet.a"
  "$BUILD/ggml/src/libggml.a"
  "$BUILD/ggml/src/ggml-metal/libggml-metal.a"
  "$BUILD/ggml/src/ggml-blas/libggml-blas.a"
  "$BUILD/ggml/src/libggml-cpu.a"
  "$BUILD/ggml/src/libggml-base.a"
)
LINK_ARGS=()
for lib in "${LIBS[@]}"; do
  [ -f "$lib" ] && LINK_ARGS+=("$lib")
done

FRAMEWORK_ARGS=()
for fw in Foundation AppKit AVFoundation CoreAudio CoreGraphics Metal MetalKit \
          Accelerate ApplicationServices Carbon; do
  FRAMEWORK_ARGS+=(-framework "$fw")
done

status=0

echo "==> Formatter rules"
swiftc -O -module-name FormatterTest \
  "$ROOT/Sources/Config.swift" \
  "$ROOT/Sources/ModelStore.swift" \
  "$ROOT/Sources/Diagnostics.swift" \
  "$ROOT/Sources/TextFormatter.swift" \
  "$ROOT/Sources/SentenceMender.swift" \
  "$ROOT/Sources/OutputReview.swift" \
  "$ROOT/Sources/SmartSpacing.swift" \
  "$ROOT/Sources/ShortStatement.swift" \
  "$ROOT/Sources/AudioAnalysis.swift" \
  "$ROOT/Sources/LLMFormatter.swift" \
  "$ROOT/Sources/Credentials.swift" \
  "$ROOT/Sources/MeetingNotes.swift" \
  "$ROOT/Sources/NotesFile.swift" \
  "$ROOT/Sources/MonoConverter.swift" \
  "$ROOT/Sources/NotesSummarizer.swift" \
  "$ROOT/Sources/Pill.swift" \
  "$ROOT/Sources/OverlayWindow.swift" \
  "$ROOT/Sources/SettingsWindow.swift" \
  "$ROOT/Tests/main.swift" \
  -o "$OUT/murmur_fmt_test" || exit 1
"$OUT/murmur_fmt_test" || status=1

echo
echo "==> Audio pipeline"
if [ ! -f "$BUILD/src/libwhisper.a" ]; then
  echo "  skipped — whisper.cpp is not built"
  exit $status
fi

swiftc -O -module-name PipelineTest \
  -import-objc-header "$ROOT/Sources/Bridging.h" \
  -Xcc -I"$WHISPER/include" \
  -Xcc -I"$WHISPER/ggml/include" \
  "$ROOT/Sources/Config.swift" \
  "$ROOT/Sources/ModelStore.swift" \
  "$ROOT/Sources/Diagnostics.swift" \
  "$ROOT/Sources/AudioAnalysis.swift" \
  "$ROOT/Sources/TextFormatter.swift" \
  "$ROOT/Sources/WhisperEngine.swift" \
  "$ROOT/Tests/pipeline/main.swift" \
  "${LINK_ARGS[@]}" "${FRAMEWORK_ARGS[@]}" -lc++ \
  -o "$OUT/murmur_pipeline_test" || exit 1

SAMPLE="${1:-$WHISPER/samples/jfk.wav}"
"$OUT/murmur_pipeline_test" "$SAMPLE" || status=1

# The remaining harnesses need a microphone, a chosen WAV, minutes of waiting
# or a billed API call, so they are only compiled here. Compiling them is the point: it is what stops them drifting out
# of sync with the API until the day someone actually needs one.
echo
echo "==> Standalone harnesses compile"
# Four at a time: each is a whole-module build of its own.
compile_harness() {
  swiftc -O -module-name Check \
    -import-objc-header "$ROOT/Sources/Bridging.h" \
    -Xcc -I"$WHISPER/include" -Xcc -I"$WHISPER/ggml/include" \
    "$ROOT/Sources/Config.swift" \
    "$ROOT/Sources/ModelStore.swift" \
    "$ROOT/Sources/Diagnostics.swift" \
    "$ROOT/Sources/AudioAnalysis.swift" \
    "$ROOT/Sources/TextFormatter.swift" \
    "$ROOT/Sources/SentenceMender.swift" \
    "$ROOT/Sources/WhisperEngine.swift" \
    "$ROOT/Sources/AudioRecorder.swift" \
    "$ROOT/Sources/LLMFormatter.swift" \
    "$ROOT/Sources/Credentials.swift" \
    "$ROOT/Sources/MeetingNotes.swift" \
    "$ROOT/Sources/MeetingTranscriber.swift" \
    "$ROOT/Sources/NotesSummarizer.swift" \
    "$ROOT/Tests/$1/main.swift" \
    "${LINK_ARGS[@]}" "${FRAMEWORK_ARGS[@]}" -lc++ \
    -o "$OUT/murmur_$1_test" >"$OUT/murmur_$1_build.log" 2>&1
  echo $? >"$OUT/murmur_$1_build.status"
}

HARNESSES=(whisper recorder engine cleanup download notes punctuation speed)
for ((i = 0; i < ${#HARNESSES[@]}; i += 4)); do
  for harness in "${HARNESSES[@]:i:4}"; do
    rm -f "$OUT/murmur_${harness}_build.status"
    compile_harness "$harness" &
  done
  wait
done
for harness in "${HARNESSES[@]}"; do
  if [ "$(cat "$OUT/murmur_${harness}_build.status" 2>/dev/null)" = 0 ]; then
    echo "  ok   $harness"
  else
    echo "  FAIL $harness"
    grep "error:" "$OUT/murmur_${harness}_build.log" | head -5
    status=1
  fi
done

exit $status
