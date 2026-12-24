# Friday

Friday is a free, open-source dictation app for Mac. Hold <kbd>Fn</kbd>, talk, and let go: clean text appears where your
cursor is, in any app. [hey-friday.app](https://hey-friday.app)

<img src=".github/dashboard.png" width="560" alt="The Friday window: Ready. Hold Fn to dictate. Recent dictations are listed below.">

- **Dictate:** hold <kbd>Fn</kbd>, talk, let go.
- **Fix writing:** select some text and double-tap <kbd>Fn</kbd>. Friday corrects the English and puts it back.
- **Your words:** Friday learns names and terms when you correct them, and you can add your own.

Speech becomes text on your Mac. No account, no subscription.

## Install

You need a Mac with Apple silicon, macOS 15 or later, and Xcode or the Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/apxxrv/friday.git
cd friday
Packaging/package-app.sh
open dist/Friday.app
```

Move `dist/Friday.app` to Applications if you want to keep it. The window that opens walks you through the rest:

1. Allow the microphone.
2. Turn on Friday under Accessibility, so it can type for you.
3. Set "Press 🌐 key to" to "Do Nothing" in Keyboard settings.
4. Wait for the speech model, a one-time download of about 460 MB.

### Cleanup (optional)

Without a key you get the plain transcript, with fillers and repeated words removed and numbers written as digits. Add a
[Groq API key](https://console.groq.com/keys) under Settings to also fix misheard words, shape long dictations into
readable text, and use the double-tap fix. The key is stored in your Keychain.

## Privacy

- Your voice never leaves the Mac, and Friday doesn't save recordings.
- Without a Groq key, none of your text leaves the Mac either.
- With a key, Friday sends Groq:
  - the text you dictate, or the text you select for a fix;
  - your word list;
  - the name of the app you are in, up to 600 characters around the cursor, and names found in the window;
  - now and then, recent dictations and names seen on screen, to find words it keeps mishearing.
- Friday won't record into password fields or read them.
- Dictations are kept in `~/Library/Application Support/friday/`, readable only by your account. You can delete them in
  Settings.
- Logs hold timings, counts and error types, never what you said.

## How it works

While you hold the key, audio is split at your pauses and each part is transcribed straight away, so little is left to do
when you let go. Rules handle fillers, repeats and numbers. The cleanup model's changes are then checked against what you
said: a change that adds meaning, drops words, alters a number or brings in a name you didn't say is thrown away. If
anything fails or takes too long, you get the plain transcript.

| Folder | What it holds |
| --- | --- |
| `Sources/FridayCore` | The logic, with no dependencies: pause splitting, text rules, cleanup and its checks, the pill's states |
| `Sources/friday` | The app: audio, typing into other apps, the pill, the dashboard |
| `Sources/fridaytests` | The tests, as a plain program so they run without Xcode |
| `site` | The website at hey-friday.app: plain files, deployed with `npx wrangler deploy` |

## Contributing

Issues and pull requests are welcome.

```sh
swift build
swift run fridaytests
```

- Keep each pull request to one change, and add a test when it touches privacy, the order of the pipeline, or text that
  could be lost or typed twice.
- Never log or commit anything a person dictated. Make up test sentences.
- Please open an issue before adding a dependency. FluidAudio is the only one.
- If the build can't find `<cmath>`, run
  `export CPLUS_INCLUDE_PATH="$(xcrun --show-sdk-path)/usr/include/c++/v1"` first.

### Building it often

macOS ties the microphone and Accessibility permissions to the app's signature, and forgets them after each rebuild
unless you sign with the same certificate. In Keychain Access, choose Certificate Assistant, then Create a Certificate.
Name it `Friday Dev`, pick "Self Signed Root" and "Code Signing". `package-app.sh` uses it from then on.

## Credits

- [FluidAudio](https://github.com/FluidInference/FluidAudio) runs the speech models (Apache 2.0).
- [Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) by NVIDIA does the transcription, in
  [Core ML form](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml) (CC BY 4.0).
- [Silero VAD](https://github.com/snakers4/silero-vad) finds the pauses (MIT).

The models are downloaded when you first run Friday and are not part of this repository.

## License

[MIT](LICENSE)
