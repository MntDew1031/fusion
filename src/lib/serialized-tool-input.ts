import { fileChangeSchema, type FileChange } from "./editor-types";

function escapeControlCharactersInsideStrings(value: string) {
  let normalized = "";
  let insideString = false;
  let escaped = false;

  for (const character of value) {
    if (!insideString) {
      normalized += character;
      if (character === '"') insideString = true;
      continue;
    }

    if (escaped) {
      normalized += character;
      escaped = false;
      continue;
    }

    if (character === "\\") {
      normalized += character;
      escaped = true;
    } else if (character === '"') {
      normalized += character;
      insideString = false;
    } else if (character === "\n") {
      normalized += "\\n";
    } else if (character === "\r") {
      normalized += "\\r";
    } else if (character === "\t") {
      normalized += "\\t";
    } else {
      normalized += character;
    }
  }

  return normalized;
}

export function parseSerializedFileChange(value: string): FileChange {
  try {
    return fileChangeSchema.parse(JSON.parse(value));
  } catch {
    return fileChangeSchema.parse(
      JSON.parse(escapeControlCharactersInsideStrings(value)),
    );
  }
}
