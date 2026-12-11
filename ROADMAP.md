# Roadmap

What's planned for Fusion, roughly in order. There are no dates: Fusion is built by one person, and plans change with feedback. Have an idea or found a bug? Open an [issue](https://github.com/MntDew1031/fusion/issues) or start a [discussion](https://github.com/MntDew1031/fusion/discussions).

## Now: 1.0 Beta 3

- Fix Fusion closing while an accessibility tool (such as VoiceOver) reads the window.
- Keep spaces between streamed reply segments on Mac.
- Make project tools work with OpenAI-compatible API endpoints that currently reject them (HTTP 400).
- Add Anthropic API-key connections. On Mac, build 476 adds the clearer provider menu and the vLLM preset for [issue #4](https://github.com/MntDew1031/fusion/issues/4).

See [known limitations](docs/macos/1.0-known-limitations.md) for what works today.

## Next

- Windows: a public signing certificate, so the "unknown publisher" warning goes away.
- Linux: automatic updates, and testing beyond Omarchy (GNOME, KDE, Ubuntu).
- Windows and Linux source code in this repository.
- Fusion 1.0 for Mac, then Windows and Linux out of preview.

## Later

- An always-on Fusion node on your own server that keeps chats, notes and projects in one place for all your devices.
- A phone app that connects to your own setup.
