# Develop Fusion

Fusion contains a Next.js web companion and a native macOS Swift package. Public Mac distribution is in preparation.

## Web companion

Use Node.js 22 and the lockfile from the repository root:

```bash
npm ci
npm run dev
```

Open `http://localhost:3000`. Configure a reachable model server in [`.env.example`](../.env.example) and copy it to your local `.env`. The [self-hosting guide](self-hosting.md) covers the portable Compose deployment.

The main source checks are:

```bash
npm run lint
npm run typecheck
npm run test:deterministic
npm run build
```

The browser journey tests require Playwright's Chromium installation. Run `npx playwright install chromium`, then `npm run test:journeys`. Its `test:device`, `test:a11y`, and `test:perf` commands cover responsive layouts, accessibility, and rendering performance. Use `npm run test:mounted` to exercise real workspace writes and rollback, and `npm run test:ssh` for the disposable Docker SSH fixture.

Web API routes are under `src/app/api`, UI components under `src/components`, and the agent and tools under `src/mastra`. Register new Mastra agents, tools, workflows, and scorers in `src/mastra/index.ts`. For current framework APIs, use the installed package documentation. See [chat sync v1](chat-sync-v1.md), its [schema](chat-sync-v1.schema.json), and the schemas for the [hosted protocol](hosted-protocol-v1.schema.json), [share](share-v1.schema.json), and [vault sync](vault-sync-v1.schema.json). The [UI module budget](quality/ui-module-budget.json) is machine-readable.

## Native Mac source build

Use a Swift 6 toolchain and the macOS SDK. From the repository root, prepare the pinned terminal renderer, then run the native tests with a fresh output directory.

```bash
python3 apps/macos/TerminalSpike/renderer/prepare.py
python3 scripts/test-macos-isolated.py --output-dir /tmp/fusion-native-tests
```

`apps/macos/script/build_and_run.sh --verify` stages and launches a locally signed developer app. Run it when the staged developer app has no unsaved work.

See the [README](../README.md) for product and provider status.
