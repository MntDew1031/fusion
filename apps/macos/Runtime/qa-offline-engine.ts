import {
  NativeWorkspaceResultBudget,
  validateNativeWorkspaceResult,
  type NativeWorkspaceExecute,
} from "../../../src/mastra/tools/native-workspace-tool-schema";
import type { NativeGenerate, NativeTextDelta } from "./protocol";
import { requireActive, requireGrant, requireHistory, historyMatches, callWorkspace, readExact } from "./qa-offline-workspace";
import { CORE_QA_PROMPTS, generateCoreCodingFixture } from "./qa-core-coding-fixture";

export const QA_INVOICE_INITIAL = "def total(items):\n    return sum(items) + 1\n";
export const QA_INVOICE_FIXED = "def total(items):\n    return sum(items)\n";
export const QA_TEST_INVOICE = "from invoice import total\n\nassert total([2, 3]) == 5\nassert total([]) == 0\nprint(\"PASS: 2 invoice checks\")\n";
export const QA_PROMPTS = Object.freeze({
  inspect: "QA fixture: inspect invoice.py",
  fix: "QA fixture: fix invoice.py",
  verify: "QA fixture: verify the saved correction",
  followUp: "QA fixture: check the result",
  hello: "QA fixture: hello",
  wait: "QA fixture: wait for Stop",
});
export const QA_OUTPUTS = Object.freeze({
  inspect: "[Synthetic QA fixture] I inspected invoice.py and test_invoice.py. The real test command failed with exit code 1 and AssertionError. Send `QA fixture: fix invoice.py` to request the reviewed edit.",
  fix: "[Synthetic QA fixture] The reviewed edit was verified by rereading both files. The real test command exited 0. Send `QA fixture: check the result` for a read-only follow-up.",
  verify: "[Synthetic QA fixture] The saved correction and unchanged test file were read back. The real test command exited 0 with PASS: 2 invoice checks. Send `QA fixture: check the result` for a read-only follow-up.",
  followUp: "[Synthetic QA fixture] A read-only follow-up confirmed the corrected invoice.py and unchanged test_invoice.py. No edit or command was repeated.",
  hello: "[Synthetic QA fixture] Hello. No workspace tool was called.",
  wait: "[Synthetic QA fixture] The bounded wait completed without a tool call.",
});

const QA_COMMAND = "python3 -B test_invoice.py";
const QA_FILES = ["invoice.py", "test_invoice.py"] as const;

async function readPair(execute: NativeWorkspaceExecute, budget: NativeWorkspaceResultBudget,
  signal: AbortSignal, grantId: string, invoiceText: string): Promise<string> {
  const hash = await readExact(execute, budget, signal, grantId, QA_FILES[0], invoiceText);
  await readExact(execute, budget, signal, grantId, QA_FILES[1], QA_TEST_INVOICE);
  return hash;
}

async function runTest(execute: NativeWorkspaceExecute, budget: NativeWorkspaceResultBudget,
  signal: AbortSignal, grantId: string, expectedExit: 0 | 1): Promise<void> {
  const { call, result } = await callWorkspace(execute, budget, signal, grantId, "runCommand",
    { path: ".", command: QA_COMMAND, timeoutSeconds: 10 });
  validateNativeWorkspaceResult(call, result, true);
  let value: unknown;
  try { value = JSON.parse(result.output); } catch { throw new Error("QA fixture command receipt is invalid."); }
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("QA fixture command receipt is invalid.");
  const receipt = value as Record<string, unknown>;
  if (receipt.status !== "completed" || receipt.exitCode !== expectedExit
    || receipt.launched !== true || receipt.truncated !== false || receipt.timedOut !== false
    || receipt.cancelled !== false || receipt.cleanupIncomplete !== false || receipt.workspaceChanged !== false
    || result.success !== (expectedExit === 0) || receipt.executionKind === "externalDocker"
    || (expectedExit === 0 ? receipt.output !== "PASS: 2 invoice checks\n"
      : typeof receipt.output !== "string" || !receipt.output.includes("AssertionError")
        || !receipt.output.includes("test_invoice.py"))) {
    throw new Error("QA fixture command did not produce the expected real test result.");
  }
}

async function boundedWait(signal: AbortSignal): Promise<void> {
  requireActive(signal);
  await new Promise<void>((resolve, reject) => {
    const timer = setTimeout(() => { signal.removeEventListener("abort", cancelled); resolve(); }, 30_000);
    function cancelled() { clearTimeout(timer); reject(signal.reason ?? new Error("QA fixture cancelled.")); }
    signal.addEventListener("abort", cancelled, { once: true });
    if (signal.aborted) cancelled();
  });
  requireActive(signal);
}

// Only fixed synthetic journeys are admitted; no model or network client is linked into this build.
export const generateNativeLocalResponse: NativeGenerate = async (
  request, signal, onTextDelta: NativeTextDelta, executeWorkspace, _executeBrowser, _onContextProgress, onContextSettled,
) => {
  try {
    if (request.provider.kind !== "custom" || request.provider.providerId !== "custom"
      || request.provider.modelId !== "fusion-offline-fixture"
      || request.provider.baseUrl !== "http://127.0.0.1:1/v1"
      || request.provider.apiKey !== undefined) {
      throw new Error("QA fixture provider route is invalid.");
    }
    if (request.fileAssistance || request.browser || request.inferenceProfile) {
      throw new Error("QA fixture supports ordinary chat only.");
    }
    if (Object.values(CORE_QA_PROMPTS).some(prompt => prompt === request.prompt)) {
      return await generateCoreCodingFixture(request, signal, onTextDelta, executeWorkspace);
    }
    let text: string;
    const budget = new NativeWorkspaceResultBudget();
    switch (request.prompt) {
      case QA_PROMPTS.inspect: {
        requireHistory(request, []);
        const grantId = requireGrant(request, ["readFile", "runCommand"]);
        await readPair(executeWorkspace, budget, signal, grantId, QA_INVOICE_INITIAL);
        await runTest(executeWorkspace, budget, signal, grantId, 1);
        text = QA_OUTPUTS.inspect;
        break;
      }
      case QA_PROMPTS.fix: {
        requireHistory(request, [
          { role: "user", content: QA_PROMPTS.inspect },
          { role: "assistant", content: QA_OUTPUTS.inspect },
        ]);
        const grantId = requireGrant(request, ["readFile", "editFile", "runCommand"]);
        const hash = await readPair(executeWorkspace, budget, signal, grantId, QA_INVOICE_INITIAL);
        const { result } = await callWorkspace(executeWorkspace, budget, signal, grantId, "editFile", {
          path: QA_FILES[0], expectedHash: hash, oldText: "return sum(items) + 1", newText: "return sum(items)",
        });
        if (!result.success) throw new Error("QA fixture reviewed edit did not complete.");
        await readPair(executeWorkspace, budget, signal, grantId, QA_INVOICE_FIXED);
        await runTest(executeWorkspace, budget, signal, grantId, 0);
        text = QA_OUTPUTS.fix;
        break;
      }
      case QA_PROMPTS.verify: {
        requireHistory(request, []);
        const grantId = requireGrant(request, ["readFile", "runCommand"]);
        await readPair(executeWorkspace, budget, signal, grantId, QA_INVOICE_FIXED);
        await runTest(executeWorkspace, budget, signal, grantId, 0);
        text = QA_OUTPUTS.verify;
        break;
      }
      case QA_PROMPTS.followUp: {
        if (!historyMatches(request, [
          { role: "user", content: QA_PROMPTS.inspect },
          { role: "assistant", content: QA_OUTPUTS.inspect },
          { role: "user", content: QA_PROMPTS.fix },
          { role: "assistant", content: QA_OUTPUTS.fix },
        ]) && !historyMatches(request, [
          { role: "user", content: QA_PROMPTS.verify },
          { role: "assistant", content: QA_OUTPUTS.verify },
        ])) throw new Error("QA fixture history does not match the requested stage.");
        const grantId = requireGrant(request, ["readFile"]);
        await readPair(executeWorkspace, budget, signal, grantId, QA_INVOICE_FIXED);
        text = QA_OUTPUTS.followUp;
        break;
      }
      case QA_PROMPTS.hello:
        requireHistory(request, []);
        text = QA_OUTPUTS.hello;
        break;
      case QA_PROMPTS.wait:
        requireHistory(request, []);
        await boundedWait(signal);
        text = QA_OUTPUTS.wait;
        break;
      default:
        throw new Error("QA fixture prompt is unsupported.");
    }
    requireActive(signal);
    await onTextDelta(text);
    requireActive(signal);
    return { text, finishReason: "stop" };
  } finally {
    // No provider request or summary was made; the original prompt/history remain intact.
    if (request.contextPolicy) await onContextSettled([]);
  }
};
