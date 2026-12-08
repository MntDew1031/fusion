import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const controllerSource = readFileSync(new URL("../src/hooks/use-transient-notice-controller.ts", import.meta.url), "utf8");
const workspaceSource = readFileSync(new URL("../src/components/ide-workspace.tsx", import.meta.url), "utf8");
const coreRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-core-runtime.ts", import.meta.url), "utf8");
const foundationSource = readFileSync(new URL("../src/hooks/use-workspace-foundation-controller.ts", import.meta.url), "utf8");

assert.match(controllerSource, /const NOTICE_DURATION_MS = 3_200/);
assert.match(controllerSource, /window\.clearTimeout\(timerRef\.current\)/);
assert.match(controllerSource, /useEffect\(\(\) => \(\) =>/);
assert.match(workspaceSource, /useWorkspaceCoreRuntime\(\{ identity, resourceId, codeWorkspaceEnabled \}\)/);
assert.match(coreRuntimeSource, /useWorkspaceFoundationController\(resourceId, codeWorkspaceEnabled\)/);
assert.match(foundationSource, /useTransientNoticeController\(closeSidebarForMobileNotice\)/);
assert.doesNotMatch(workspaceSource, /noticeTimerRef/);

console.log("Fusion transient notice ownership and cleanup regression passed.");
