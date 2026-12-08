# Fusion

Fusion is a local-first agent for local models. Chat about a project, edit code, and run approved tools from the Mac app. Connect Ollama, llama.cpp, LiteLLM, or another OpenAI-compatible server that you control. The web companion and headless Node runtime can run on your own infrastructure.

**Public beta.** See [known limitations](docs/macos/1.0-known-limitations.md) before relying on Fusion for important work.

## Download

- **Mac — 1.0 Beta 1 (macOS 14+).** Download the DMG from [GitHub Releases](https://github.com/MntDew1031/fusion/releases/tag/fusion-1.0.0-466). Updates are available in the app.
- **Windows — Early Preview (x64).** Download the installer from the [Windows Preview prerelease](https://github.com/MntDew1031/fusion/releases/tag/windows-preview-latest). Windows shows an “unknown publisher” warning because the build has no public signing certificate yet. Click **More info → Run anyway**. Updates are available in the app.
- **Linux — Early Preview (x86_64).** Download the AppImage or `.deb` from [GitHub Releases](https://github.com/MntDew1031/fusion/releases). Only lightly tested, on one Omarchy (Arch + Hyprland) laptop. Expect rough edges. There are no automatic updates yet. Check the Releases page for new builds.

## Start on Mac

1. Open the DMG, move Fusion to Applications, and launch it.
2. In **Settings → Models**, add the URL of your local model server and choose a model.
3. Start a chat and, if needed, grant access to a project folder.

The [self-hosting guide](docs/self-hosting.md) covers the Web Beta companion. [Development](docs/development.md) covers source builds and tests. An iPhone app is planned.

## Optional account providers

Fusion can use Codex through your own ChatGPT account or Claude Code through your own Anthropic account and installed CLI. You sign in with those providers and are responsible for your use under their terms and usage policies. API-key connections are also available. Fusion does not include or redistribute either CLI.

Fusion is independent and is not affiliated with, endorsed by, or sponsored by OpenAI or Anthropic. OpenAI, ChatGPT, Codex, Anthropic, Claude, and Claude Code are trademarks of their respective owners; names here describe compatibility only.

## License and community

Fusion is source-available under [Apache License 2.0 with the Commons Clause](LICENSE). You may use it personally or at work. Selling Fusion or a service whose value derives substantially from Fusion requires a separate agreement with **Obsidian Raven**. For commercial licensing, open a thread in the **Commercial licensing** category in [GitHub Discussions](https://github.com/MntDew1031/fusion/discussions).

See [Contributing](CONTRIBUTING.md) for pull requests and the [CLA](CLA.md). Report vulnerabilities using [private vulnerability reporting](SECURITY.md), not a public issue.
