import type { BrowserFrameValue } from "./browser-frame-broker";

type ToolContent = { type?: string; data?: string; mimeType?: string };

function toolContent(result: unknown): ToolContent[] {
  if (!result || typeof result !== "object") return [];
  if ("content" in result && Array.isArray(result.content)) return result.content as ToolContent[];
  const attached = (result as Record<PropertyKey, unknown>)[Symbol.for("mastra.mcp.callToolContent")];
  return Array.isArray(attached) ? attached as ToolContent[] : [];
}

function jpegSize(data: Buffer) {
  if (data.length < 4 || data[0] !== 0xff || data[1] !== 0xd8) return null;
  let offset = 2;
  while (offset + 8 < data.length) {
    if (data[offset] !== 0xff) {
      offset += 1;
      continue;
    }
    const marker = data[offset + 1];
    if (marker === 0xd8 || marker === 0xd9) {
      offset += 2;
      continue;
    }
    const length = data.readUInt16BE(offset + 2);
    if (length < 2 || offset + 2 + length > data.length) return null;
    if ((marker >= 0xc0 && marker <= 0xc3) || (marker >= 0xc5 && marker <= 0xc7) || (marker >= 0xc9 && marker <= 0xcb) || (marker >= 0xcd && marker <= 0xcf)) {
      return { width: data.readUInt16BE(offset + 7), height: data.readUInt16BE(offset + 5) };
    }
    offset += 2 + length;
  }
  return null;
}

export function decodeBrowserFrame(result: unknown): BrowserFrameValue {
  const image = toolContent(result).find((part) => part.type === "image" && part.data);
  if (!image?.data) throw new Error("The browser frame could not be captured.");
  const mimeType = image.mimeType ?? "image/png";
  const data = Buffer.from(image.data, "base64");
  let width = 1_280;
  let height = 720;
  if (mimeType === "image/png" && data.length >= 24 && data.subarray(1, 4).toString("ascii") === "PNG") {
    width = data.readUInt32BE(16);
    height = data.readUInt32BE(20);
  } else if (mimeType === "image/jpeg") {
    const size = jpegSize(data);
    if (size) ({ width, height } = size);
  }
  return { src: `data:${mimeType};base64,${image.data}`, data, mimeType, width, height };
}
