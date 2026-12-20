# Murmur

Hold a key, talk, and the text appears wherever your cursor is. Murmur is a
menu-bar dictation app for macOS that runs speech recognition on your own Mac
with whisper.cpp. Your audio never leaves the machine.

It also takes meeting notes. One menu click records your microphone and
whatever the Mac is playing, transcribes both sides as the call goes on, and
saves a Markdown file when you stop.

There is one optional network feature. If you add an Anthropic API key, Murmur
sends the finished transcript text to Claude to repair grammar and to collapse
spoken self-corrections, and it asks Claude for a summary at the end of a
meeting. Without a key everything stays local and both features stay off.

## Requirements

- An Apple silicon Mac on macOS 13 or later. Recording the other side of a call
  needs macOS 14.4 or later.
- Xcode command line tools and `cmake` to build.
- About 1.6 GB of disk for the speech model.

## Install

```bash
git clone https://github.com/nashyD/murmur.git
cd murmur
./scripts/fetch-whisper.sh
./scripts/make-signing-identity.sh
./build.sh
./scripts/install.sh
```

`fetch-whisper.sh` clones whisper.cpp v1.9.2 into `vendor/` and builds its
static libraries with Metal. `make-signing-identity.sh` creates a self-signed
code-signing certificate in your login keychain, once. macOS ties the
Accessibility and Microphone permissions to the signature, so a stable
certificate means you grant them once and keep them across rebuilds. Skip that
script and `build.sh` falls back to ad-hoc signing, which works but makes macOS
ask again after every build.

`install.sh` quits a running copy, copies the app to `/Applications` and starts
it. Add `--login` to have it start when you log in.

There is no notarized download yet. Building from source is the way in.

## First run

A setup window walks through three things.

1. **The speech model.** Murmur downloads `ggml-large-v3-turbo` (1.6 GB) from
   the whisper.cpp repository on Hugging Face, checks its SHA-256 and stores it
   in `~/Library/Application Support/Murmur/models/`. If you already have the
   file, put it there and the step is done.
2. **Microphone.** The standard macOS prompt.
3. **Accessibility.** This is what lets Murmur see the key being held and paste
   the result. System Settings opens on the right pane.

A launch loads the model in one to two seconds and then runs one short
warm-up decode, so the first dictation is as quick as the ones after it.

## Dictating

Hold **Right Option**, speak, let go. A pill near the bottom of the screen shows
a level meter while you talk and a spinner while Murmur works. The text is
pasted into whatever had focus.

A tap shorter than 0.35 seconds is ignored. **Escape** throws away a dictation
before it pastes.

A mouse side button works as the key too. Click **Key** in the menu until it
reads "mouse button", then press the button you want. Murmur keeps that button
for itself while it is the dictation key, so it stops sending Back or Forward
to your browser.

| Mode | Gesture |
|---|---|
| `hold` | Record while the key is down. The default. |
| `toggle` | Tap to start, tap again to stop. |
| `hybrid` | Hold to talk. A quick tap latches recording on until the next tap. |

Long dictations are transcribed while you keep talking. Once ten seconds are
waiting, Murmur cuts at the longest pause it can find and decodes that piece,
so letting go of the key leaves only the last stretch to process.

Whisper writes a full stop wherever it hears about half a second of silence,
and people stop to think in the middle of a sentence. Left alone, a dictation
with thinking pauses comes out as a row of fragments. Murmur reads the grammar
of each fragment and joins the ones that cannot stand alone back onto their
sentence. It only touches punctuation and the capital letter that follows.
Every word stays as whisper heard it. `mendSentences` turns this off.

The same step looks after the places where a long dictation was cut. Whisper
treats each piece as a whole recording, so it opens every piece with a capital
and closes most with a full stop or a question mark. A piece that carries on a
sentence loses that capital, and a question mark that sits at a cut is checked
against what follows before it is kept.

A dictation that lands straight after other text gets a space in front of it.
Murmur asks the focused field what sits before the insertion point. Where an
app will not say, it adds the space only if its own last paste went into that
app and no key or mouse button has been pressed since. `smartSpacing` turns
this off.

Short dictations go in without a closing full stop. A single sentence of four
words or fewer is pasted bare, so a name said into a search box arrives as
`MrBeast` and a quick reply as `Sounds good`. One sentence going into a
one-line field, such as a search box or an address bar, loses its full stop at
any length when the app reports what kind of field it is. Question marks,
exclamation marks and anything with two sentences are left alone.
`shortStatementWords` sets the limit, and 0 keeps every full stop.

## Output review

Murmur reads its own finished dictations for flaws a person would spot at a
glance. It looks for a capital in the middle of a sentence, a sentence with no
verb, a verb with no subject, a question mark on a statement, two words run
together, doubled words or marks, a sentence that stops on "the", and a row of
very short sentences.

The reading happens on a heartbeat, every ten minutes by default, and off the
main thread, so it never delays a paste. Each beat writes one line of counts to
the log. **Copy Output Review** in the menu puts the tally and the latest
flawed sentences on the clipboard.

Nothing dictated is written to disk for this unless you set `outputReviewLog`.
With it on, each flawed sentence goes to `~/.murmur/review.jsonl`, one JSON
object per line, capped at 1 MB. The file exists so the rules can be improved
from real misses. The review reports what it finds and leaves the text alone.

## Meeting notes

Choose **Start Meeting Notes** from the menu and **Stop Meeting Notes** when the
call ends. Murmur writes one Markdown file per meeting into
`~/Documents/Murmur Notes/`.

- Your microphone is labelled **Me**. Everything the Mac plays is labelled
  **Them**, so several people on the far end appear as one speaker.
- Each side is cut into turns at pauses and transcribed while the meeting is
  still running. The file on disk is updated after every turn, which means a
  crash or a flat battery costs you the last few seconds.
- The audio is never written to disk. Samples are dropped as soon as they have
  been transcribed.
- On speakers, your microphone hears the far end too. Murmur drops a microphone
  turn when its words match what the Mac was playing at the same moment.
  Headphones avoid the problem entirely and give a cleaner transcript.
- The first time you record, macOS asks to let Murmur record system audio. It
  is the "System Audio Recording Only" permission. Murmur does not ask for
  screen recording. If you decline, the notes contain your side only and say so.

With an API key set, Murmur sends the finished transcript to Claude when you
stop and puts a title, summary, decisions, action items and open questions
above the transcript. That request uses `claude-opus-5-5` by default and takes
a few seconds to a minute. The transcript is saved first, so nothing waits on
the network.

## The cleanup pass

Rules handle most of the formatting on their own. They strip fillers and
stutters, turn spoken punctuation into marks, fix the spelling of names you
list, and discard the sentences whisper invents when it hears silence.

The optional cleanup pass runs after the rules. It sends the text to Claude
(`claude-haiku-5-5` by default) with one job, which is to produce what you
would have typed. "Send it Tuesday, no wait, Thursday" comes out as "Send it
Thursday."

It is built so that it can only improve on the rules output.

- No key, no network, an HTTP error or a timeout all end the same way. The
  rules text is pasted.
- The reply is streamed. If the first token has not arrived after 3.5 seconds
  Murmur gives up on the call and pastes the rules text.
- The model has to wrap its answer in `<cleaned>` tags. A reply that answers
  your dictation as if it were a question breaks that contract and is thrown
  away.
- A reply cut off by the token limit is thrown away too.

A typical dictation costs about a hundredth of a cent at current Haiku 5.5
prices and adds roughly half a second.

### Where the key lives

Choose **Set API Key…** from the menu. The key goes into your login keychain.
Murmur also reads `ANTHROPIC_API_KEY` when you start it from a shell, and it
still accepts `llmApiKey` in the config file for older setups.

If you use Anthropic's `ant` command line tool and are signed in, you can tick
**Use Anthropic CLI Sign-In** in the menu. That is off until you tick it.

## Memory

The model takes about 1.9 GB while it is loaded. After 15 minutes without a
dictation Murmur frees it and drops to roughly 240 MB. The next key press reads
the model back in while you are still talking, which takes one and a half to
two seconds. macOS can also ask for the memory sooner when the system is short.

`modelIdleMinutes` changes the wait, and `0` keeps the model loaded for good.

## Config

`~/.murmur/config.json`. Choose **Reload Config** from the menu after editing.
A file with a typo in it still loads. Murmur keeps every field it can read,
uses defaults for the rest, leaves your file untouched and says in the menu
what is wrong.

| Field | What it does |
|---|---|
| `hotkey` | `rightOption`, `rightCommand`, `fn` or `mouse`. |
| `hotkeyMouseButton` | Which mouse button, counted from zero as macOS does, so 3 and 4 are the usual side buttons. `0` means the next side button you press is taken. |
| `hotkeyMode` | `hold`, `toggle` or `hybrid`. |
| `spokenPunctuation` | `safe` converts phrases that are almost never ordinary words, such as "question mark" and "new paragraph". `full` adds "period", "comma" and "colon". `off` converts nothing. |
| `vocabulary` | Misheard spelling mapped to the right one. |
| `vocabularyPrompt` | Names and jargon handed to the recognizer before it starts, so they come out right the first time. This is the field that helps most. |
| `fillerWords`, `aggressiveFillers` | Words to strip. The second list is empty by default because "you know" and "I mean" are sometimes meant. |
| `beamSize` | Decoder beam width, default 5. |
| `streamingEnabled` | Transcribe at pauses while you keep talking. |
| `mendSentences` | Rejoin sentences the recognizer broke at a pause, default true. |
| `smartSpacing` | Put a space in front of a dictation that follows other text, default true. |
| `shortStatementWords` | A single sentence this short is pasted without its closing full stop, default 4. 0 keeps every full stop. |
| `outputReview` | Check finished dictations for obvious flaws and keep a tally, default true. |
| `outputReviewMinutes` | Minutes between review heartbeats, default 10. |
| `outputReviewLog` | Also write flawed sentences to `~/.murmur/review.jsonl`, default false. |
| `maxRecordingSeconds` | Ceiling on one dictation, default 300. |
| `modelIdleMinutes` | Minutes before the model is freed, default 15. `0` never frees it. |
| `unloadUnderMemoryPressure` | Let macOS reclaim the model early, default true. |
| `llmFormatting` | The cleanup pass. On by default and inert without a key. |
| `llmModel` | Model for cleanup, default `claude-haiku-5-5`. |
| `llmUseCLISignIn` | Use the `ant` sign-in when no key is set, default false. |
| `notesDirectory` | Where meeting notes are saved. |
| `notesCaptureSystemAudio` | Record the Mac's own audio during a meeting, default true. |
| `notesSummary`, `notesModel` | Ask Claude for a summary when a meeting ends, and with which model. |
| `historyLimit`, `persistHistory` | How many past dictations the menu keeps, and whether they are written to disk. They are kept in memory only by default. |
| `preserveClipboard` | Put your clipboard back after pasting. |
| `showOverlay`, `soundFeedback` | The floating pill and the start and stop ticks. |

## What stops a dictation going wrong

The worst failure for a dictation app is text you never said landing in a
window you were not looking at. Whisper does this readily. Hand it a quiet room
and it returns a fluent, punctuated sentence it learned from subtitle files.

So Murmur decides from the audio whether anything gets pasted.

- A clip with nothing audible in it never reaches the decoder.
- A clip whose loudness barely changes is treated as noise, however loud it is.
  Speech has gaps between syllables, and a fan or room tone holds one level.
- If the audio held no speech, nothing is pasted whatever whisper returned. The
  text still goes into History, so a wrong call costs one menu click.
- A transcript with no letters or digits left in it is discarded.

Other failures it guards against:

| Failure | What happens |
|---|---|
| The key-up event never arrives | A watchdog checks the real modifier state and ends the dictation. |
| macOS disables the key listener | It is re-armed from the callback and from a half-second health check. |
| The audio graph stops delivering buffers | Detected after 1.6 seconds and rebuilt under the recording. |
| Sleep in the middle of a dictation | The recording ends with a reason and the graph is rebuilt on wake. |
| Two copies running | A lock file. The second copy exits. |
| The clipboard restored before a slow app read it | The restore waits, and only happens if the clipboard is still Murmur's. |
| Pasting into a password field | Detected. The text stays on the clipboard and the pill says so. |
| Headphones plugged in during a meeting | The microphone and the system audio tap are both rebuilt, and timestamps stay in step with the clock. |

**Copy Diagnostics** in the menu puts the recent log and the state of each of
these on the clipboard. The full log is `~/.murmur/murmur.log`.

## Numbers

Measured on an M5 MacBook Air with 24 GB, on versions 1.4 to 1.6. Treat them
as one machine's results.

| What | Result |
|---|---|
| Wait from key-up to text, median over 24 logged dictations | 1.2 s |
| Decoding a streamed piece of 8 to 12 seconds, model warm | 0.5 to 1.3 s, median 1.1 s |
| A 60 second dictation, wait after key-up | 1.0 s |
| Model reload after an idle release, with warm-up | 1.4 to 1.8 s |
| Memory with the model loaded | about 1.9 GB |
| Memory after the idle release | about 240 MB |
| Cleanup call on Haiku 5.5 | 0.4 to 0.7 s |
| A 52 second two-voice test call, transcribed | 7 to 16 s |
| Sentence ends written for ten test dictations with thinking pauses, 36 spoken | 102 without mending, 40 with |

The ten dictations in the last row use a synthetic voice with pauses written
in. Real speech will differ.

## Tests

```bash
./Tests/run.sh
```

The first suite needs only a compiler. It runs 169 checks over the formatting
rules, sentence mending, where a streamed dictation is cut, spacing, short
statements, the output review, the cleanup and summary request shapes, config
loading, and how meeting notes are ordered, de-duplicated and written.

The second suite needs the model and runs 30 checks against real audio. It
covers speech against steady noise at four volumes, trimming, gain recovery on
a quiet microphone, where a segment boundary lands, and whether a dictation
decoded in streamed pieces says the same thing as one decoded whole.

The script also compiles seven standalone harnesses under `Tests/`, which keeps
them from drifting away from the code. `Tests/notes` feeds two audio files
through the meeting pipeline as the two sides of a call. `Tests/punctuation`
replays a recording through cutting, decoding and mending, and prints the text
before and after.

What has had less testing so far is live capture of the Mac's own audio during
a real call. The pipeline behind it is covered by the harness above.

`docs/wispr-flow-test.md` is a sheet for comparing Murmur with Wispr Flow by
hand: twenty lines to dictate into both, then a week of normal use.

## Uninstall

Quit Murmur from its menu, then:

```bash
rm -rf /Applications/Murmur.app ~/.murmur "$HOME/Library/Application Support/Murmur"
```

If you used `--login`, also remove
`~/Library/LaunchAgents/com.nashdavis.murmur.plist`. The saved API key is in
Keychain Access under `com.nashdavis.murmur`.

## Layout

```
Sources/
  AppDelegate.swift        menu bar, wiring, the dictation state machine
  HotkeyMonitor.swift      event tap on the held key, with a watchdog
  AudioRecorder.swift      microphone to 16 kHz mono, supervised
  AudioAnalysis.swift      voice activity, trimming, gain, segment cutting
  WhisperEngine.swift      whisper.cpp context, warm-up, idle release
  SentenceMender.swift     rejoins sentences whisper broke at a pause or a cut
  SmartSpacing.swift       the space between one dictation and the next
  ShortStatement.swift     no full stop on a few words or a search term
  OutputReview.swift       reads finished dictations for obvious flaws
  TextFormatter.swift      the rules that turn a transcript into written text
  LLMFormatter.swift       the Claude cleanup pass
  Credentials.swift        Keychain, environment and CLI sign-in
  TextInjector.swift       clipboard paste with restore
  MeetingRecorder.swift    microphone and system audio for a meeting
  SystemAudioTap.swift     Core Audio process tap
  MeetingTranscriber.swift cuts each side into turns and decodes them
  MeetingNotes.swift       ordering, echo removal, Markdown
  NotesSummarizer.swift    the Claude summary
  ModelStore.swift         model download and checksum
  SetupWindow.swift        first-run window
  Config.swift             settings, lenient JSON
  History.swift            recent dictations
  OverlayWindow.swift      the floating pill
  Diagnostics.swift        rotating log
scripts/                   fetch-whisper, make-signing-identity, install
Tests/                     run.sh, the two suites, seven harnesses
```

## Contributing

Bug reports and pull requests are welcome. `CONTRIBUTING.md` says how to build,
test and report a bad transcription. Report a security problem privately, as
`SECURITY.md` describes.

## License

MIT. Speech recognition is whisper.cpp, also MIT. See
`THIRD-PARTY-NOTICES.md`.
