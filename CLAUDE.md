# Friday

System-wide dictation for macOS: hold a key, talk, clean text appears where the cursor is. It will later grow into voice-to-action, but dictation comes first and has to be excellent.

README.md is for people using or changing Friday; this file is what an agent needs to know. Personal rules go in `CLAUDE.local.md`, which git ignores.

## How we work
- Lean code. Comments only state intent (what something is for and why), never narrate the code.
- No Markdown files beyond this one and the README. Keep both short and current.
- Tests only where they protect real behavior: privacy rules, pipeline order, no lost or duplicated text, the pill state machine. No mirrored second suite of every test.
- Never put real dictations, names or recordings in the repo. Make up test sentences.
- One change per pull request.

## Build (Command Line Tools are enough)
- `export CPLUS_INCLUDE_PATH="$(xcrun --show-sdk-path)/usr/include/c++/v1"` before building, so FluidAudio's C++ finds `<cmath>`.
- No XCTest: tests run as a small executable target (`swift run <name>tests`).
- SwiftUI macros may be missing from the newest CLT SDK; the macOS 26.5 SDK worked before.
- `Packaging/package-app.sh` builds and signs `dist/Friday.app`. Without a "Friday Dev" certificate it signs ad hoc, and macOS then forgets the mic and Accessibility grants on each rebuild.
- Only approved dependency: FluidAudio (Parakeet + Silero VAD). Ask before adding anything else.

## How it is built
1. **Dictation.** Key release to text should stay under 700 ms at p95, with no text lost or typed twice.
   - Pipeline: key-down → capture → pause-split → Parakeet per segment → numbers + vocabulary rules → LLM cleanup → insert.
   - Capture through Core Audio (AUHAL) into a ring buffer, kept warm. Avoid AVAudioEngine's stale-format crash on Bluetooth rate changes.
   - Mic: when the default input is Bluetooth and a built-in mic exists, record from the built-in one. Test on real AirPods; the old AVAudioEngine version of this failed with `noInputFormat`.
   - Pauses: Silero VAD. Close a segment after 500 ms or more of silence, pad 150 ms on each side, drop segments with under 250 ms of speech, and cap segments at 14 s (cut at the quietest frame). Transcribe each segment with offline Parakeet v3 while the user is still talking. No fixed chunks; they cut and repeated words.
   - Safety net: if more than 300 ms of a segment's detected speech isn't covered by tokens, transcribe that segment once more. Never the whole clip; long audio takes a lossy path.
   - Cleanup has two paths, both started while the user is still talking. The whole text is rewritten and `Faithfulness` checks it word by word; if that is rejected, late or fails, per-sentence edits (span → replacement) are used instead. All cleanup shares 5 s from key release, then the plain text goes in. Prompt order: instructions and word list first so Groq's prompt cache hits, transcript last.
   - Neither path may bring in a name the speaker didn't say. A word-list or on-screen term is accepted only where it sounds like the words it replaces, and a real word never grows into a longer name ("Friday" → "FridayCore").
   - Vocabulary: match names by sound and give the LLM only the top few candidates per suspicious span.
   - Insert with one Accessibility `AXSelectedText` write into the element captured at key-down. Fall back to typed keystrokes (20 UTF-16 units per event). If both fail, put the text on the clipboard and say so. Never lose text, never send it twice.
   - Prewarm Parakeet with a silent transcription at launch, on wake, and after about 3 minutes idle. Keep one connection to the cleanup provider open.
2. **The pill.** One non-activating `NSPanel` at bottom center, created once. Everything grows out of it and collapses back into it.
   - States: idle (a small, calm rounded mark with no animation and no timers), listening (level bars), working, message, card.
   - Springs with no bounce: 0.35 s to grow, 0.28 s to collapse. Content crossfades in 150 ms. Reduce Motion means fades only.
   - One state machine drives every visual. Text is inserted first, then the pill animates; the pipeline never waits on UI. Working gives up after 8 s.
   - Level bars render in one `Canvas` at 30 Hz, mounted only while listening.
3. **Dashboard.** Warm and human. The first screen says "Ready. Hold Fn to dictate." and shows recent dictations, or the setup steps while something is missing. Same voice and shape as the pill: its navigation is the pill, opened. One color (`Style.attention`), only for something that needs the user. Reads files and permissions only while open.

## Hard facts
- Fn as the trigger needs macOS "Press Globe key → Do Nothing". Hold to dictate (90 ms). Double-tap (300 ms) fixes the English of the selected text with the cleanup model at high reasoning; the fix only replaces a selection that has not changed, otherwise it goes to the clipboard.
- Parakeet over Whisper: Whisper scored better on raw word error but invented meaning. Accuracy stack measured in order: numbers rules, then vocabulary, then cleanup.
- Numbers: change a spoken number to digits only if it converts back to the same words. Unguarded rules turned "two thousand four hundred dollars" into "$200400".
- Keep model names in one config with an environment override and a fallback. Groq retires models without notice.
- Audio tap callbacks must be `@Sendable`; under Swift 6 they trap when called on the audio thread.
- Without Accessibility, `CGEvent.post` fails silently. Poll `AXIsProcessTrusted()` instead of asking for a relaunch.
- Read the Keychain off the main thread, after the window shows.
- Use `/usr/bin/log`, not `log` (zsh builtin), when debugging.
- Privacy: logs hold durations, counts, and error kinds only. Never transcripts, device names, or device IDs. History file is 0600. Screen context goes only to the cleanup prompt. Refuse to record into password fields.
