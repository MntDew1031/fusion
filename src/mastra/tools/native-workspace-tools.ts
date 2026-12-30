import { randomUUID } from "node:crypto";
import { createTool } from "@mastra/core/tools";
import { NATIVE_WORKSPACE_OUTSIDE_EDIT_TOOL_NAMES, nativeQwenBoundedReadFileRangeInputSchema, nativeQwenInitialReadFileRangeInputSchema, nativeWorkspaceDeclaredCommandInputSchema, nativeWorkspaceFullAccessInputSchemas, nativeWorkspaceInputSchemas, nativeWorkspaceResultSchema, nativeWorkspaceSchema, parseNativeQwenBoundedReadFileRangeInput, parseNativeQwenInitialReadFileRangeInput, parseNativeWorkspaceInput, type NativeWorkspace, type NativeWorkspaceExecute, type NativeWorkspaceToolName } from "./native-workspace-tool-schema";

const descriptions: Record<NativeWorkspaceToolName, string> = {
  listDirectory: "List entries in a selected project directory. Use '.' for its root.",
  readFile: "Read a complete UTF-8 project file and its SHA256 hash. Files above 262144 bytes fail explicitly.",
  readFileRange: "Read at most 200 complete lines and 16384 UTF-8 content bytes from a file up to 262144 bytes. startLine is one-based. Returns the full-file SHA256 for editing; follow nextStartLine when truncated.",
  editFile: "Apply one exact nonempty oldText replacement with newText under Fusion's native approval policy. Both fragments are at most 16384 UTF-8 bytes; resulting complete file is at most 262144 bytes. Supply the latest full-file SHA256 expectedHash; oldText must occur exactly once. Prefer this for larger files instead of regenerating them.",
  searchFiles: "Search project filenames and text for a literal query. Use '.' for the root. Results are bounded.",
  createFile: "Create a new project file with complete UTF-8 text, at most 262144 bytes. Never overwrite an existing file. Native approval may be required.",
  replaceFile: "Replace a project file with complete text, at most 262144 UTF-8 bytes. First read it and supply its exact SHA256 expectedHash. Native approval may be required.",
  createDirectory: "Create one empty directory within the selected project. Its parent must already exist; any destination collision fails. Fusion applies the user-selected review or Full Access mode.",
  movePath: "Move or rename one regular UTF-8 project file, at most 262144 bytes, to an unused project-relative destination with an existing parent. Directory moves, binary files, links, overwrites and case-only renames are unavailable. Fusion applies the user-selected review or Full Access mode.",
  runCommand: "Run one native command in the selected project directory (path may be dot). command is at most 8192 UTF-8 bytes; timeoutSeconds is 1–120, default 30. Ordinary commands run offline with a fixed PATH. Set requestsNetwork to true when this exact shell command needs outbound network access. Fusion applies the chat's approval policy and retains the workspace, scratch and credential protections for the run. Direct Node scripts use `node relative.cjs` with a project-relative entry path and the signed bundled Node runtime. That offline form is limited to 115 seconds and supports no extra flags, shell syntax, npm/npx, addons, FFI or child commands. Local Worker declared commands stay offline. Check the receipt before retrying a command or Docker action.",
  trashPath: "Propose moving one project file or folder to Trash. Fusion reviews every file name and complete content before Apply or Decline; a changed item needs a new review. Nothing moves before Apply. Never use this to permanently delete data.",
};

const fullAccessDescriptions: Partial<Record<NativeWorkspaceToolName, string>> = {
  listDirectory: "List entries in the selected project or an accessible absolute directory. Use '.' for the project root.",
  readFile: "Read a complete UTF-8 file (project-relative or accessible absolute path) and its SHA256 hash. Files above 262144 bytes fail explicitly.",
  readFileRange: "Read at most 200 complete lines and 16384 UTF-8 content bytes from a project-relative or accessible absolute file up to 262144 bytes. startLine is one-based. Returns the full-file SHA256 for editing; follow nextStartLine when truncated.",
  editFile: "Apply one exact nonempty oldText replacement with newText in a project-relative or accessible absolute path under Full Access. Both fragments are at most 16384 UTF-8 bytes; resulting complete file is at most 262144 bytes. Supply the latest full-file SHA256 expectedHash; oldText must occur exactly once.",
  searchFiles: "Search filenames and text for a literal query in the selected project or an accessible absolute path. Use '.' for the project root. Results are bounded.",
  createFile: "Create a new file with complete UTF-8 text (project-relative or accessible absolute path), at most 262144 bytes. Never overwrite an existing file.",
  replaceFile: "Replace an existing file with complete text (project-relative or accessible absolute path), at most 262144 bytes. First read it and supply its exact SHA256 expectedHash.",
  createDirectory: "Create one empty directory at a project-relative or accessible absolute path. Its parent must already exist; any destination collision fails.",
  movePath: "Move or rename one regular UTF-8 file, at most 262144 bytes, using project-relative or accessible absolute paths with an existing parent. Directory moves, binary files, links, overwrites and case-only renames are unavailable.",
  runCommand: "Run one native command directly under Full Access from a working directory inside the selected project. command is at most 8192 UTF-8 bytes; timeoutSeconds is 1–120, default 30. Commands run without review with network access and full user-account reach including Fusion's own data. Check every exit receipt; a failed command may still change files.",
  trashPath: "Propose moving one project-relative file or folder to Trash for native review. Never use this to permanently delete data.",
};

type DockerApprovalMode = NonNullable<Extract<NativeWorkspace, { version: 1 }>["dockerApprovalMode"]>;

const dockerPermissions: Record<DockerApprovalMode, string> = {
  askForApproval: "Ask for approval reviews the exact arguments before each supported Docker command.",
  approveForMe: "Approve for me can run ps, images, logs, inspect, stats, and port, plus stop, start, restart, rm, or kill for this project's Fusion containers. Safe project Compose up, down, ps, and logs, frozen builds, and loopback runs can proceed. Other supported actions require approval.",
  fullAccessV2: "Full access runs supported Docker and Docker Compose commands directly on the local Docker Desktop daemon.",
};

export function nativeDockerGuidance(mode: DockerApprovalMode | undefined): string {
  if (mode === undefined) return "";
  return dockerPermissions[mode] + " Use a standalone Docker command. Fusion supports container queries, lifecycle changes, frozen builds, detached runs, and image-only Compose up, down, ps, and logs. Pull a missing image before starting it. Push, exec, and prune follow the current review mode. Mounts, privileged or host-PID containers, and Docker credentials are unavailable. Stop cancels the client. Existing containers keep running.";
}

function workspaceTool<K extends NativeWorkspaceToolName>(name: K, scope?: "full" | "outside-edit", guidance = "") {
  const baseDescription = scope === "full" ? fullAccessDescriptions[name] ?? descriptions[name] : descriptions[name];
  const description = guidance ? baseDescription + " " + guidance : baseDescription;
  return createTool({
    id: `native-workspace-${name}`,
    description: scope === "outside-edit"
      ? description + " An exact clean absolute path can request one outside edit under the current approval mode."
      : description,
    inputSchema: scope ? nativeWorkspaceFullAccessInputSchemas[name] : nativeWorkspaceInputSchemas[name],
    outputSchema: nativeWorkspaceResultSchema,
    execute: async (input, context) => {
      if (context?.abortSignal?.aborted) throw new Error("Workspace call cancelled.");
      const grant = nativeWorkspaceSchema.parse(context?.requestContext?.get("native-workspace"));
      const execute = context?.requestContext?.get("native-workspace-execute") as NativeWorkspaceExecute | undefined;
      if (!grant.tools.includes(name) || typeof execute !== "function") throw new Error("Workspace tool was not granted.");
      const result = await execute({ callId: randomUUID(), grantId: grant.grantId, toolName: name,
        arguments: parseNativeWorkspaceInput(grant, name, input) });
      if (context?.abortSignal?.aborted) throw new Error("Workspace call cancelled.");
      return nativeWorkspaceResultSchema.parse(result);
    },
  });
}

// Registration is inert: only a per-run in-process host callback can execute these.
export const nativeWorkspaceTools = {
  listDirectory: workspaceTool("listDirectory"), readFile: workspaceTool("readFile"), readFileRange: workspaceTool("readFileRange"), editFile: workspaceTool("editFile"),
  searchFiles: workspaceTool("searchFiles"), createFile: workspaceTool("createFile"),
  replaceFile: workspaceTool("replaceFile"), createDirectory: workspaceTool("createDirectory"),
  runCommand: workspaceTool("runCommand"),
  movePath: workspaceTool("movePath"), trashPath: workspaceTool("trashPath"),
};

const nativeWorkspaceFullAccessTools = {
  listDirectory: workspaceTool("listDirectory", "full"), readFile: workspaceTool("readFile", "full"), readFileRange: workspaceTool("readFileRange", "full"), editFile: workspaceTool("editFile", "full"),
  searchFiles: workspaceTool("searchFiles", "full"), createFile: workspaceTool("createFile", "full"),
  replaceFile: workspaceTool("replaceFile", "full"), createDirectory: workspaceTool("createDirectory", "full"),
  runCommand: workspaceTool("runCommand", "full"),
  movePath: workspaceTool("movePath", "full"), trashPath: workspaceTool("trashPath", "full"),
};

// This is deliberately a distinct tool object. Supplying a union schema to the
// ordinary chat agent would let a model choose raw shell text in a task run.
const nativeWorkspaceOutsideEditTools = {
  ...nativeWorkspaceTools,
  ...Object.fromEntries(NATIVE_WORKSPACE_OUTSIDE_EDIT_TOOL_NAMES.map(name => [name, workspaceTool(name, "outside-edit")])),
};

const declaredRunCommandTool = createTool({
  id: "native-workspace-runCommand",
  description: "Run one predeclared Local Worker validation check. Select only a commandId supplied in this task's instructions. The native host fixes its command text, working directory, timeout and sandbox; do not provide command text or timeout.",
  inputSchema: nativeWorkspaceDeclaredCommandInputSchema,
  outputSchema: nativeWorkspaceResultSchema,
  execute: async (input, context) => {
    if (context?.abortSignal?.aborted) throw new Error("Workspace call cancelled.");
    const grant = nativeWorkspaceSchema.parse(context?.requestContext?.get("native-workspace"));
    const execute = context?.requestContext?.get("native-workspace-execute") as NativeWorkspaceExecute | undefined;
    if (grant.version !== 2 || !grant.tools.includes("runCommand") || typeof execute !== "function") throw new Error("Declared Local Worker command was not granted.");
    const result = await execute({ callId: randomUUID(), grantId: grant.grantId, toolName: "runCommand",
      arguments: parseNativeWorkspaceInput(grant, "runCommand", input) });
    if (context?.abortSignal?.aborted) throw new Error("Workspace call cancelled.");
    return nativeWorkspaceResultSchema.parse(result);
  },
});

const qwenInitialReadFileRangeTool = createTool({
  id: "native-workspace-readFileRange",
  description: descriptions.readFileRange,
  inputSchema: nativeQwenInitialReadFileRangeInputSchema,
  outputSchema: nativeWorkspaceResultSchema,
  execute: async (input, context) => {
    if (context?.abortSignal?.aborted) throw new Error("Workspace call cancelled.");
    const requestContext = context?.requestContext;
    const grant = nativeWorkspaceSchema.parse(requestContext?.get("native-workspace"));
    const execute = requestContext?.get("native-workspace-execute") as NativeWorkspaceExecute | undefined;
    if (requestContext?.get("native-local-worker") !== true || !grant.tools.includes("readFileRange") || typeof execute !== "function") throw new Error("Workspace tool was not granted.");
    const argumentsForHost = parseNativeQwenInitialReadFileRangeInput(input);
    const result = await execute({ callId: randomUUID(), grantId: grant.grantId, toolName: "readFileRange", arguments: argumentsForHost });
    if (context?.abortSignal?.aborted) throw new Error("Workspace call cancelled.");
    return nativeWorkspaceResultSchema.parse(result);
  },
});

const qwenBoundedReadFileRangeTool = createTool({
  id: "native-workspace-readFileRange",
  description: "Read at most 20 complete lines from a project file. startLine is one-based and maxLines must be 1 through 20. Returns the full-file SHA256 for later edits; follow nextStartLine only for the small ranges you need.",
  inputSchema: nativeQwenBoundedReadFileRangeInputSchema,
  outputSchema: nativeWorkspaceResultSchema,
  execute: async (input, context) => {
    if (context?.abortSignal?.aborted) throw new Error("Workspace call cancelled.");
    const requestContext = context?.requestContext;
    const grant = nativeWorkspaceSchema.parse(requestContext?.get("native-workspace"));
    const execute = requestContext?.get("native-workspace-execute") as NativeWorkspaceExecute | undefined;
    if (requestContext?.get("native-local-worker") !== true || !grant.tools.includes("readFileRange") || typeof execute !== "function") throw new Error("Workspace tool was not granted.");
    const result = await execute({ callId: randomUUID(), grantId: grant.grantId, toolName: "readFileRange",
      arguments: parseNativeQwenBoundedReadFileRangeInput(input) });
    if (context?.abortSignal?.aborted) throw new Error("Workspace call cancelled.");
    return nativeWorkspaceResultSchema.parse(result);
  },
});

export type NativeQwenRangeCompatibility = "initial" | "bounded";

export function nativeWorkspaceToolsFor(workspace: NativeWorkspace, qwenRangeCompatibility?: NativeQwenRangeCompatibility) {
  const tools = workspace.version === 2
    ? { ...nativeWorkspaceTools, runCommand: declaredRunCommandTool,
    }
    : workspace.allowsOutsidePaths === true
      ? nativeWorkspaceFullAccessTools
      : workspace.allowsOutsideEdits === true ? nativeWorkspaceOutsideEditTools : nativeWorkspaceTools;
  const describedTools = workspace.version === 1 && workspace.dockerApprovalMode
    ? { ...tools, runCommand: workspaceTool("runCommand", workspace.allowsOutsidePaths ? "full" : undefined,
        nativeDockerGuidance(workspace.dockerApprovalMode)) }
    : tools;
  return qwenRangeCompatibility === "initial"
    ? { ...describedTools, readFileRange: qwenInitialReadFileRangeTool }
    : qwenRangeCompatibility === "bounded"
      ? { ...describedTools, readFileRange: qwenBoundedReadFileRangeTool }
      : describedTools;
}
