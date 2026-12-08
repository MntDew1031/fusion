# macOS CLI compatibility

Fusion uses the verified CLI executable and keeps its existing process sandbox.

| CLI | Minimum | Runtime tested | Later versions |
| --- | --- | --- | --- |
| Claude Code | 2.1.301 | 2.1.301 and 2.1.318 | Newer verified versions use the same parser with a Settings note. |
| Codex | 0.169.0 | 0.169.0 and 0.174.0 | Newer verified versions show a Settings note. Schema probe failures appear in Diagnostics. |

Fusion checks three things as it handles Claude Code and Codex frames.

1. **Fusion tools.** The call must name a tool Fusion offered to this turn and supply valid arguments. A refused call returns a tool error when it can be correlated to this turn.
2. **Permission requests.** Fusion actions use the existing review flow. Vendor permission requests with no matching Fusion action are refused, with a bounded reason in Diagnostics.
3. **Identity.** Replies, tool receipts, and completion signals must belong to the owning connection, request and chat turn. Fusion keeps exact native tool receipt and publication checks.

Fusion uses streamed answer text and the CLI's terminal status. Supplemental final text and telemetry do not determine whether a successful turn finishes. Unknown metadata and notifications can be ignored and counted. Diagnostics keeps bounded counts and sanitized rejection categories without storing frame payloads.

Qualify a new version with versioned frame shapes and replay through the actual parser. The tested range in Settings reflects completed qualification.
