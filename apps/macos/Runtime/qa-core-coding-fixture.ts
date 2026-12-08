import { setTimeout as delay } from "node:timers/promises";
import { NativeWorkspaceResultBudget, validateNativeWorkspaceResult, type NativeWorkspaceExecute } from "../../../src/mastra/tools/native-workspace-tool-schema";
import type { GenerateRequest, NativeGenerateResult, NativeTextDelta } from "./protocol";
import { callWorkspace, readExact, requireActive, requireGrant, requireHistory } from "./qa-offline-workspace";

// Compiled only into the isolated offline QA helper, never the normal runtime.
export const CORE_QA_FILES = Object.freeze({
  "prices.py": { initial: "def subtotal(items):\n    return sum(items) + 1\n", fixed: "def subtotal(items):\n    return sum(items)\n" },
  "invoice.py": {
    initial: "from prices import subtotal\n\ndef total(items, delivery):\n    return subtotal(items) - delivery\n",
    fixed: "from prices import subtotal\n\ndef total(items, delivery):\n    return subtotal(items) + delivery\n",
  },
  "test_invoice.py": {
    initial: "from prices import subtotal\nfrom invoice import total\n\nassert subtotal([2, 3]) == 5\nassert subtotal([]) == 0\nassert total([2, 3], 2) == 7\nassert total([], 0) == 0\nprint(\"PASS: 4 core coding checks\")\n",
    fixed: "from prices import subtotal\nfrom invoice import total\n\nassert subtotal([2, 3]) == 5\nassert subtotal([]) == 0\nassert total([2, 3], 2) == 7\nassert total([], 0) == 0\nprint(\"PASS: 4 core coding checks\")\n",
  },
});
export const CORE_QA_PROMPTS = Object.freeze({
  inspect: "Core QA: inspect and run the failing invoice test",
  fix: "Core QA: review both invoice corrections",
  verify: "Core QA: verify both saved corrections",
  followUp: "Core QA: confirm saved files without replay",
});
export const CORE_QA_OUTPUTS = Object.freeze({
  inspect: "[Synthetic core QA]\n\nThe real command failed with exit 1. Both implementation files need a correction; the test stays unchanged.\n\n| File | Observed defect |\n| --- | --- |\n| prices.py | Adds an unwanted unit |\n| invoice.py | Subtracts delivery |\n\n```python\nassert subtotal([2, 3]) == 5\n```\n\nSend `Core QA: review both invoice corrections` for two separately reviewed edits.",
  fix: "[Synthetic core QA]\n\nBoth reviewed edits were reread and verified. The test file is unchanged; no test command ran during this turn.\n\n| File | Saved correction |\n| --- | --- |\n| prices.py | Sum items without an extra unit |\n| invoice.py | Add delivery |\n\nInspect the editor and diff, preserve any unsaved work, and close source tabs before sending `Core QA: verify both saved corrections`.",
  verify: "[Synthetic core QA]\n\nAll three saved files were verified before the real command exited 0.\n\n```text\nPASS: 4 core coding checks\n```\n\nRestart normally, inspect tool history, then send `Core QA: confirm saved files without replay`.",
  followUp: "[Synthetic core QA]\n\nThe three saved files match the verified correction. This follow-up only read files; it made no edit and ran no command. Inspect the earlier failed and passed command records in tool history to verify their preservation.",
});

function priorStages(stages: readonly ("inspect" | "fix" | "verify")[]) {
  return stages.flatMap(stage => [
    { role: "user" as const, content: CORE_QA_PROMPTS[stage] },
    { role: "assistant" as const, content: CORE_QA_OUTPUTS[stage] },
  ]);
}

export async function generateCoreCodingFixture(request: GenerateRequest, signal: AbortSignal,
  onTextDelta: NativeTextDelta, execute: NativeWorkspaceExecute): Promise<NativeGenerateResult> {
  const budget = new NativeWorkspaceResultBudget();
  const stage = request.prompt === CORE_QA_PROMPTS.inspect ? "inspect"
    : request.prompt === CORE_QA_PROMPTS.fix ? "fix"
      : request.prompt === CORE_QA_PROMPTS.verify ? "verify"
        : request.prompt === CORE_QA_PROMPTS.followUp ? "followUp" : undefined;
  if (!stage) throw new Error("Core QA prompt is unsupported.");
  requireHistory(request, priorStages(stage === "inspect" ? [] : stage === "fix" ? ["inspect"]
    : stage === "verify" ? ["inspect", "fix"] : ["inspect", "fix", "verify"]));
  const grantId = requireGrant(request, stage === "fix" ? ["readFile", "editFile"]
    : stage === "inspect" || stage === "verify" ? ["readFile", "runCommand"] : ["readFile"]);
  const hashes = new Map<string, string>();
  for (const [path, versions] of Object.entries(CORE_QA_FILES)) {
    hashes.set(path, await readExact(execute, budget, signal, grantId, path,
      stage === "followUp" || stage === "verify" ? versions.fixed : versions.initial));
  }
  if (stage === "fix") {
    for (const path of ["prices.py", "invoice.py"] as const) {
      const versions = CORE_QA_FILES[path];
      const { result } = await callWorkspace(execute, budget, signal, grantId, "editFile", {
        path, expectedHash: hashes.get(path), oldText: versions.initial, newText: versions.fixed,
      });
      if (!result.success) throw new Error(`Core QA reviewed edit of ${path} did not complete; no further action was attempted.`);
      await readExact(execute, budget, signal, grantId, path, versions.fixed);
    }
    await readExact(execute, budget, signal, grantId, "test_invoice.py", CORE_QA_FILES["test_invoice.py"].fixed);
  }
  if (stage === "inspect" || stage === "verify") {
    const { call, result } = await callWorkspace(execute, budget, signal, grantId, "runCommand", {
      path: ".", command: "python3 -B test_invoice.py", timeoutSeconds: 10,
    });
    validateNativeWorkspaceResult(call, result, true);
    const receipt: unknown = JSON.parse(result.output);
    if (!receipt || typeof receipt !== "object" || Array.isArray(receipt)) throw new Error("Core QA command receipt is invalid.");
    const value = receipt as Record<string, unknown>;
    const expectedExit = stage === "inspect" ? 1 : 0;
    if (value.status !== "completed" || value.exitCode !== expectedExit || value.launched !== true
      || value.truncated !== false || value.timedOut !== false || value.cancelled !== false
      || value.cleanupIncomplete !== false || value.workspaceChanged !== false
      || value.executionKind === "externalDocker" || result.success !== (expectedExit === 0)
      || (stage === "verify" ? value.output !== "PASS: 4 core coding checks\n"
        : typeof value.output !== "string" || !value.output.includes("AssertionError") || !value.output.includes("test_invoice.py"))) {
      throw new Error("Core QA command did not produce the expected real test result.");
    }
  }
  const text = CORE_QA_OUTPUTS[stage];
  // Split inside fences and rows so the native UI observes provisional blocks.
  for (let offset = 0; offset < text.length; offset += 24) {
    requireActive(signal);
    await onTextDelta(text.slice(offset, offset + 24));
    await delay(20, undefined, { signal });
  }
  requireActive(signal);
  return { text, finishReason: "stop" };
}
