export const BROWSER_FRAME_STREAM_CONTENT_TYPE = "application/x-fusion-browser-frame-stream";

const HEADER_BYTES = 4;
const MAX_HEADER_BYTES = 4_096;
const MAX_FRAME_BYTES = 16 * 1024 * 1024;

export interface BrowserFrameStreamHeader {
  readonly version: 1;
  readonly revision: number;
  readonly mimeType: string;
  readonly width: number;
  readonly height: number;
  readonly source: "capture" | "inflight" | "cache" | "screencast";
  readonly capturedAt: number;
  readonly durationMs: number;
}

export interface BrowserFrameStreamPacket {
  readonly header: BrowserFrameStreamHeader;
  readonly data: Uint8Array;
}

const encoder = new TextEncoder();
const decoder = new TextDecoder();

function positiveInteger(value: unknown, label: string) {
  if (!Number.isSafeInteger(value) || Number(value) < 0) {
    throw new Error(`Invalid browser frame ${label}.`);
  }
  return Number(value);
}

function parseHeader(value: unknown): BrowserFrameStreamHeader {
  if (!value || typeof value !== "object") throw new Error("Invalid browser frame header.");
  const candidate = value as Record<string, unknown>;
  const mimeType = typeof candidate.mimeType === "string" ? candidate.mimeType : "";
  const source = candidate.source;
  if (candidate.version !== 1 || !/^image\/[a-z0-9.+-]+$/i.test(mimeType)) {
    throw new Error("Unsupported browser frame header.");
  }
  if (source !== "capture" && source !== "inflight" && source !== "cache" && source !== "screencast") {
    throw new Error("Invalid browser frame source.");
  }
  const width = positiveInteger(candidate.width, "width");
  const height = positiveInteger(candidate.height, "height");
  if (width < 1 || width > 16_384 || height < 1 || height > 16_384) {
    throw new Error("Invalid browser frame viewport.");
  }
  return {
    version: 1,
    revision: positiveInteger(candidate.revision, "revision"),
    mimeType,
    width,
    height,
    source,
    capturedAt: positiveInteger(candidate.capturedAt, "capture time"),
    durationMs: positiveInteger(candidate.durationMs, "duration"),
  };
}

export function encodeBrowserFrameStreamPacket(
  header: BrowserFrameStreamHeader,
  data: Uint8Array,
) {
  const headerData = encoder.encode(JSON.stringify(header));
  if (headerData.byteLength > MAX_HEADER_BYTES) throw new Error("Browser frame header is too large.");
  if (data.byteLength > MAX_FRAME_BYTES) throw new Error("Browser frame payload is too large.");
  const packet = new Uint8Array(HEADER_BYTES + headerData.byteLength + HEADER_BYTES + data.byteLength);
  const view = new DataView(packet.buffer);
  view.setUint32(0, headerData.byteLength, false);
  packet.set(headerData, HEADER_BYTES);
  view.setUint32(HEADER_BYTES + headerData.byteLength, data.byteLength, false);
  packet.set(data, HEADER_BYTES + headerData.byteLength + HEADER_BYTES);
  return packet;
}

/**
 * Incrementally decodes Fusion's length-prefixed browser frame protocol.
 * The decoder retains at most one incomplete packet and rejects hostile sizes
 * before allocating a frame-sized buffer.
 */
export class BrowserFrameStreamDecoder {
  private pending = new Uint8Array(0);

  push(chunk: Uint8Array): BrowserFrameStreamPacket[] {
    if (chunk.byteLength === 0) return [];
    const merged = new Uint8Array(this.pending.byteLength + chunk.byteLength);
    merged.set(this.pending);
    merged.set(chunk, this.pending.byteLength);
    this.pending = merged;

    const packets: BrowserFrameStreamPacket[] = [];
    let offset = 0;
    while (this.pending.byteLength - offset >= HEADER_BYTES) {
      const view = new DataView(this.pending.buffer, this.pending.byteOffset + offset);
      const headerLength = view.getUint32(0, false);
      if (headerLength < 2 || headerLength > MAX_HEADER_BYTES) {
        throw new Error("Invalid browser frame header length.");
      }
      const payloadLengthOffset = offset + HEADER_BYTES + headerLength;
      if (this.pending.byteLength - payloadLengthOffset < HEADER_BYTES) break;
      const payloadLength = new DataView(
        this.pending.buffer,
        this.pending.byteOffset + payloadLengthOffset,
        HEADER_BYTES,
      ).getUint32(0, false);
      if (payloadLength > MAX_FRAME_BYTES) throw new Error("Browser frame payload exceeds the limit.");
      const payloadOffset = payloadLengthOffset + HEADER_BYTES;
      const packetEnd = payloadOffset + payloadLength;
      if (this.pending.byteLength < packetEnd) break;

      const headerText = decoder.decode(this.pending.subarray(offset + HEADER_BYTES, payloadLengthOffset));
      let headerValue: unknown;
      try {
        headerValue = JSON.parse(headerText);
      } catch {
        throw new Error("Invalid browser frame header JSON.");
      }
      packets.push({
        header: parseHeader(headerValue),
        data: this.pending.slice(payloadOffset, packetEnd),
      });
      offset = packetEnd;
    }

    if (offset > 0) this.pending = this.pending.slice(offset);
    if (this.pending.byteLength > MAX_HEADER_BYTES + MAX_FRAME_BYTES + (HEADER_BYTES * 2)) {
      throw new Error("Browser frame stream buffer exceeds the limit.");
    }
    return packets;
  }

  reset() {
    this.pending = new Uint8Array(0);
  }
}
