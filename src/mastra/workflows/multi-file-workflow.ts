import { createStep, createWorkflow } from "@mastra/core/workflows";
import { z } from "zod";
import { fileChangeSchema } from "@/lib/editor-types";

export const multiFileWorkflowInputSchema = z.object({
  summary: z.string().min(1).max(1_000),
  files: z.array(fileChangeSchema).min(2).max(20),
});

const plannedChangeSchema = multiFileWorkflowInputSchema.extend({
  totalCharacters: z.number().int().nonnegative(),
  overwriteCount: z.number().int().nonnegative(),
});

const planChanges = createStep({
  id: "plan-multi-file-change",
  description: "Inventory and size every proposed file change.",
  inputSchema: multiFileWorkflowInputSchema,
  outputSchema: plannedChangeSchema,
  execute: async ({ inputData }) => ({
    ...inputData,
    totalCharacters: inputData.files.reduce(
      (total, file) => total + file.content.length,
      0,
    ),
    overwriteCount: inputData.files.filter((file) => file.mode === "overwrite")
      .length,
  }),
});

const validateChanges = createStep({
  id: "validate-multi-file-change",
  description: "Reject duplicate or unsafe paths before staging the bundle.",
  inputSchema: plannedChangeSchema,
  outputSchema: plannedChangeSchema,
  execute: async ({ inputData }) => {
    const paths = inputData.files.map((file) =>
      file.path.replaceAll("\\", "/").replace(/^\.\//, ""),
    );

    if (new Set(paths).size !== paths.length) {
      throw new Error("A multi-file change cannot contain duplicate paths.");
    }

    if (
      paths.some(
        (filePath) =>
          !filePath ||
          filePath.startsWith("/") ||
          filePath.split("/").includes(".."),
      )
    ) {
      throw new Error("All files must stay inside the virtual workspace.");
    }

    return {
      ...inputData,
      files: inputData.files.map((file, index) => ({
        ...file,
        path: paths[index],
      })),
    };
  },
});

const stageChanges = createStep({
  id: "stage-multi-file-change",
  description: "Return one atomic bundle for the IDE to apply.",
  inputSchema: plannedChangeSchema,
  outputSchema: plannedChangeSchema.extend({
    staged: z.literal(true),
  }),
  execute: async ({ inputData }) => ({ ...inputData, staged: true as const }),
});

export const multiFileWorkflow = createWorkflow({
  id: "multi-file-implementation",
  description:
    "Validate and stage complex changes spanning two or more files. The agent must use this workflow for multi-file generation.",
  inputSchema: multiFileWorkflowInputSchema,
  outputSchema: plannedChangeSchema.extend({
    staged: z.literal(true),
  }),
})
  .then(planChanges)
  .then(validateChanges)
  .then(stageChanges)
  .commit();
