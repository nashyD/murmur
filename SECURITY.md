# Security

Murmur listens to the microphone, watches for one key and pastes into other
apps. A flaw in any of that matters, so please report it privately.

## Reporting

Use GitHub's private reporting: open the **Security** tab of this repository
and choose **Report a vulnerability**. Please do not open a public issue for a
security problem. Fixes go into the latest release only.

## What Murmur does with your data

- Audio is transcribed on your Mac. It is held in memory and dropped once it
  has been transcribed. It is never written to disk and never sent anywhere.
- Dictated text is pasted and kept in a short in-memory history. It is written
  to disk only if you set `persistHistory` or `outputReviewLog`.
- The log at `~/.murmur/murmur.log` records timings and sizes, never the text.
- Meeting notes are saved as Markdown in the folder you choose.
- The Anthropic API key, if you add one, is stored in your login keychain.

## Network use

- The speech model is downloaded once from Hugging Face and its SHA-256 is
  checked before it is used.
- With an API key set, or the Anthropic CLI sign-in ticked in the menu,
  finished transcript text is sent to `api.anthropic.com` for the cleanup pass
  and for meeting summaries. Without either, Murmur makes no other network
  requests.

## Permissions

- **Microphone**, to hear you.
- **Accessibility**, to see the dictation key and to paste.
- **System Audio Recording**, only for meeting notes, and only if you allow it.
