# Bundled Node.js runtime

The Apple silicon release uses the official [Node.js 24.22.3
archive](https://nodejs.org/dist/v24.22.3/node-v24.22.3-darwin-arm64.tar.xz).
Before placing it in `apps/macos/.build/vendor-node/`, verify the
[signed SHA-256 manifest](https://nodejs.org/dist/v24.22.3/SHASUMS256.txt.asc)
using the [Node.js release signing keys](https://github.com/nodejs/release-keys).
The signing fingerprint for this release is
`5BE8A3F6C8A5C01D106C0AD820B1A390B168D356`.

Packaging checks the pinned archive hash before extraction and checks the
executable and license hashes before signing. To update Node, verify the
new release and replace the version and all three pins in
`stage_node_runtime` in `apps/macos/script/packaging_common.sh`.
Keep the binary under `Contents/Resources/Updater/fusion-node` so the existing
updater resource comparison includes it. The sibling `node-LICENSE` is the
complete upstream license, including bundled third-party notices.

Only the Node helper gets `com.apple.security.cs.allow-jit`. Recheck V8
execution with the hardened runtime and then test a disposable signed QA
app with `build_qa_profile.sh --hardened-runtime --bundled-node`. Use an
explicit loopback model fixture for chat qualification. The updater uses
the same app signature and designated requirement checks as before.
