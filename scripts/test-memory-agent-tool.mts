import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { RequestContext } from "@mastra/core/request-context";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-memory-agent-tool-test-"));
process.env.FUSION_MEMORY_DATA_ROOT = root;

const { inspectMemoryVaultTool, writeMemoryVaultTool } = await import("../src/mastra/tools/memory-tools");
const { loadMemoryVaultContext, readMemoryDocument, writeMemoryDocument } = await import("../src/lib/memory-vault");
const { chatMemoryPublicPath } = await import("../src/lib/chat-server-memory");

try {
  const ownerId = "agent-tool-owner";
  const workspaceKey = "server-ssh-example-compute-5";
  const requestContext = new RequestContext();
  requestContext.set("memory-owner-id", ownerId);
  requestContext.set("memory-vault", { workspaceKey, defaultWriteFolder: `workspaces/${workspaceKey}/project-memory`, inventory: [], loaded: [], truncated: false });
  requestContext.set("agent-access-mode", "full-access");
  const result = await writeMemoryVaultTool.execute?.({
    destination: "default",
    relativePath: "food.md",
    content: "# Food preferences\n\n- Likes donuts.\n",
    mode: "create",
    explanation: "Remember the user's stated food preference.",
  }, { requestContext } as never);
  assert.ok(result && "path" in result, `Unexpected tool result: ${JSON.stringify(result)}`);
  assert.equal(result.path, `workspaces/${workspaceKey}/project-memory/food.md`);
  assert.match((await readMemoryDocument(ownerId, `workspaces/${workspaceKey}/project-memory/food.md`)).content, /donuts/);
  const localNote = `workspaces/${workspaceKey}/project-memory/food.md`;
  const otherNote = "workspaces/server-other/food.md";
  await writeMemoryDocument(ownerId, { path: otherNote, content: "Other server also likes donuts.", mode: "create" });
  requestContext.set("memory-vault", await loadMemoryVaultContext(ownerId, workspaceKey, { scopeServer: true }));
  requestContext.set("web-code-workspace-enabled", false);
  const matches = await inspectMemoryVaultTool.execute?.({ action: "search", query: "donuts" }, { requestContext } as never);
  assert.ok(matches && "matches" in matches);
  assert.deepEqual(matches.matches.map(({ path }) => path), [chatMemoryPublicPath(ownerId, localNote)]);
  await assert.rejects(Promise.resolve(inspectMemoryVaultTool.execute?.({ action: "read", path: chatMemoryPublicPath(ownerId, otherNote) }, { requestContext } as never)), /outside/);
  const note = await inspectMemoryVaultTool.execute?.({ action: "read", path: matches.matches[0].path }, { requestContext } as never);
  assert.ok(note && "document" in note);
  assert.doesNotMatch(note.document.path, /server-ssh/);
  console.log("Memory agent write tool regression passed.");
} finally {
  await rm(root, { recursive: true, force: true });
}
