import { randomUUID } from "node:crypto";
import { createTool } from "@mastra/core/tools";
import { nativeMemoryProviderInputSchemas, nativeMemoryResultSchema, nativeMemorySchema, type NativeMemoryExecute, type NativeMemoryToolName } from "./native-memory-tool-schema";

const descriptions = {
  memory_inspect: "List bounded Markdown notes and folders in the selected Fusion memory vault. No filesystem root or arbitrary path is exposed.",
  memory_read: "Read one Markdown note by its vault-relative path from memory_inspect. Returns text and SHA256 hash for safe updates.",
  memory_write: "Create or update a Markdown note in the selected vault. Use relativePath such as note.md below the chosen destination, without shared/ or handoffs/ in relativePath. Omit destination for the chat default, or use lowercase handoffs or another existing scoped folder. For updates, first read and supply expectedHash. A missing expectedHash creates only; it never overwrites.",
};

function memoryTool<K extends NativeMemoryToolName>(name: K) {
  return createTool({
    id: name, description: descriptions[name], inputSchema: nativeMemoryProviderInputSchemas[name], outputSchema: nativeMemoryResultSchema,
    execute: async (input, context) => {
      if (context?.abortSignal?.aborted) throw new Error("Memory call cancelled.");
      const grant = nativeMemorySchema.parse(context?.requestContext?.get("native-memory"));
      const execute = context?.requestContext?.get("native-memory-execute") as NativeMemoryExecute | undefined;
      if (!grant.tools.includes(name) || typeof execute !== "function") throw new Error("Memory tool was not granted.");
      const result = await execute({ callId: randomUUID(), grantId: grant.grantId, toolName: name,
        arguments: nativeMemoryProviderInputSchemas[name].parse(input) });
      if (context?.abortSignal?.aborted) throw new Error("Memory call cancelled.");
      return nativeMemoryResultSchema.parse(result);
    },
  });
}

export const nativeMemoryTools = {
  memory_inspect: memoryTool("memory_inspect"),
  memory_read: memoryTool("memory_read"),
  memory_write: memoryTool("memory_write"),
};
