# Contributing

Bug reports and pull requests are welcome.

## Reporting a bad transcription

Open an issue with three things: what you said, what Murmur pasted, and the app
you were dictating into. If the words were right and the punctuation was wrong,
say where you paused. Most punctuation bugs come from a pause.

**Copy Diagnostics** in the menu puts the recent log on the clipboard. The log
records timings and sizes and never what you said, so it is safe to paste into
an issue. **Copy Output Review** does include sentences you dictated. Read it
before you share it.

## Building and testing

```bash
./scripts/fetch-whisper.sh
./scripts/make-signing-identity.sh
./build.sh
./Tests/run.sh
```

The first test suite needs only a compiler and takes a few seconds. The second
needs the speech model and runs against real audio.

## Changing a rule

The text rules live in `Sources/TextFormatter.swift`,
`Sources/SentenceMender.swift` and `Sources/ShortStatement.swift`. Each rule
has checks in `Tests/main.swift`. A rule change should arrive with the sentence
that prompted it as a new check, plus a check that a sentence the rule must
leave alone is still left alone. The mender in particular may change
punctuation and capitals and must never change a word.

## What fits

A change needs to leave these true.

- Audio is processed on the Mac and is never written to disk.
- Nothing you dictate is written to disk unless you turn that on.
- The network is used for the model download and for the optional Claude
  features, which stay off without a key.

The app has one dependency, whisper.cpp. Please keep it that way unless there
is no other way to do the job.

## License

By contributing you agree that your work is released under the MIT license in
`LICENSE`.
