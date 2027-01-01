<h1><img src="public/icons/fusion-192.png" alt="" width="48" height="48" align="absmiddle"> Fusion</h1>

<p>
  <a href="LICENSE"><img alt="Apache 2.0 with the Commons Clause" src="https://img.shields.io/badge/license-Apache--2.0%20%2B%20Commons%20Clause-6550a3?style=flat"></a>
  <a href="#downloads"><img alt="macOS, Windows, Linux and Web" src="https://img.shields.io/badge/platforms-macOS%20%7C%20Windows%20%7C%20Linux%20%7C%20Web-586271?style=flat"></a>
  <a href="https://github.com/MntDew1031/fusion/releases"><img alt="Latest stable Mac release" src="https://img.shields.io/github/v/release/MntDew1031/fusion?style=flat"></a>
  <img alt="Local-first" src="https://img.shields.io/badge/local--first-416851?style=flat">
  <a href="https://github.com/MntDew1031/fusion/discussions"><img alt="Discussions" src="https://img.shields.io/badge/Discussions-GitHub-586271?style=flat"></a>
</p>

A local-first agent for local models.

### A shopping-list fix

Ask Fusion to remove a duplicate, review the proposed edit, then follow up in Side Chat.

<img src="docs/images/fusion-demo.gif" alt="Full Fusion window showing a duplicate milk question, approval, result, and a follow-up in the docked Side Chat." width="880">

<sub>Mac Beta 525</sub>

## What it does

- Connect to Ollama, llama.cpp, LiteLLM, or another OpenAI-compatible model server you control. On Mac, the provider menu includes **OpenAI (frontier models)**, **OpenRouter**, **OpenAI compatible**, and a **vLLM** preset.
- Ask about a project and review proposed file edits in a diff before applying them.
- Grant access to a project folder and approve tool calls and terminal commands as needed.
- Optionally connect Codex or Claude Code through your own account.

### Workspace

Keep your project conversation on the left and a temporary Side Chat on the right.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/fusion-mac-hero-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/fusion-mac-hero-light.png">
  <img src="docs/images/fusion-mac-hero-light.png" alt="Full Fusion workspace with Shopping-List on the left and the Side Chat tab on the right." width="880">
</picture>

### Diff review

Review the changed lines in shopping.py before choosing Apply change.

<img src="docs/images/fusion-mac-approval.png" alt="Full Fusion workspace behind the shopping.py review, with both changed lines and Apply change visible." width="880">

### Side Chat

Ask a follow-up in the right panel while the main conversation stays open.

<img src="docs/images/fusion-mac-side-chat.png" alt="Full Fusion window with both conversations and the Side Chat answer about the saved list." width="880">

## Downloads

| Platform | Status | Get it |
| --- | --- | --- |
| Mac | 1.0.0 Stable, build 534 (macOS 14+, Apple Silicon) | [DMG](https://github.com/MntDew1031/fusion/releases/tag/fusion-1.0.0-534), notarized by Apple. With **Ask for approval** on, Fusion asks before the agent changes, renames, or deletes your project files. Updates are available in the app. |
| Windows | Early Preview (x64) | [Installer](https://github.com/MntDew1031/fusion/releases/tag/windows-0.8.0-dev.27-80028) (dev.27). Windows shows an “unknown publisher” warning because the build has no public signing certificate yet. Click **More info → Run anyway**. Updates are available in the app. |
| Linux | Early Preview (x86_64) | [AppImage or `.deb`](https://github.com/MntDew1031/fusion/releases/tag/linux-0.8.17) (0.8.17). Only lightly tested, on one Omarchy (Arch + Hyprland) laptop. Expect rough edges. There are no automatic updates yet. Check the Releases page for new builds. If your file manager can't open the AppImage, run it from a terminal. |
| Web | Early Preview | [Self-host with Docker Compose](docs/self-hosting.md). |

See [known limitations](docs/macos/1.0-known-limitations.md) before relying on Fusion for important work. What's coming next is in the [roadmap](ROADMAP.md).

## Start on Mac

1. Open the DMG, move Fusion to Applications, and launch it.
2. In **Settings → Models**, choose your provider, add the server URL if needed, and pick a model. The **vLLM** preset starts at `http://localhost:8000/v1` and accepts an optional API key.
3. Start a chat and, if needed, grant access to a project folder.

[Development](docs/development.md) covers source builds and tests. An iPhone app is planned.

## Web Early Preview

| Browser | Phone browser |
| --- | --- |
| <img src="docs/images/fusion-web-chat.png" alt="Fusion Web chat in a desktop browser" width="600"> | <img src="docs/images/fusion-web-phone.png" alt="Fusion Web chat in a phone browser" width="200"> |

## Optional account providers

On Mac, Fusion supports Codex and Claude Code as optional account providers. Mac packages can include the open-source Codex CLI (Apache-2.0) and its license. Claude Code requires a separate supported CLI installation. Sign in with your own account and follow each provider's terms and usage policies. OpenAI, OpenRouter, and compatible servers also support API-key connections on Mac.

Fusion is independent and is not affiliated with, endorsed by, or sponsored by OpenAI or Anthropic. OpenAI, ChatGPT, Codex, Anthropic, Claude, and Claude Code are trademarks of their respective owners; names here describe compatibility only.

## License and community

Fusion is source-available under [Apache License 2.0 with the Commons Clause](LICENSE). You may use it personally or at work. Selling Fusion or a service whose value derives substantially from Fusion requires a separate agreement with **Obsidian Raven**. For commercial licensing, open a thread in the **Commercial licensing** category in [GitHub Discussions](https://github.com/MntDew1031/fusion/discussions).

See [Contributing](CONTRIBUTING.md) for pull requests and the [CLA](CLA.md). Report vulnerabilities using [private vulnerability reporting](SECURITY.md), not a public issue.
