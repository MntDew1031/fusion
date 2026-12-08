import { z } from "zod";
import { webNodeOrigin } from "./web-node-origin";

const pairingCode = /^[0123456789ABCDEFGHJKMNPQRSTVWXYZ]{6}$/i;
const grant = z.literal("pairing-management");
const uuid = z.uuidv4();
const device = z.strictObject({
  nodeId: uuid,
  deviceId: uuid,
  deviceToken: z.string().regex(/^fna1_[A-Za-z0-9_-]{43}$/),
});
const issuedDevice = z.object({ ...device.shape, issuer: z.string() });
const pairReply = device.extend({ issuer: z.string(), scope: grant });
const handshake = z.object({
  protocolVersion: z.literal(1),
  minClientProtocol: z.number().int().min(0).max(1),
  maxClientProtocol: z.number().int().min(1),
  issuer: z.string(),
  nodeId: uuid,
  scope: grant,
});
const errorReply = z.object({ protocolVersion: z.literal(1), error: z.object({ code: z.string() }) });
const scopeReply = z.object({ pairingScope: z.string().regex(/^[a-f0-9]{64}$/) });
const fixture = process.env.NEXT_PUBLIC_FUSION_NODE_FIXTURE;
const origin = z.string().max(160).refine((value) => webNodeOrigin(value, fixture) === value);
const name = z.string().trim().min(1).max(80).regex(/^[^\p{Cc}\p{Cs}\p{Bidi_Control}]+$/u);
const entry = z.strictObject({
  id: uuid,
  origin,
  label: name,
  device: device.optional(),
});
const maxServers = 16;
const entriesSchema = z.array(entry).max(maxServers);
type Entry = z.infer<typeof entry>;

export type PairedServerRow = Omit<Entry, "device"> & { status: "paired" | "revoked" | "unavailable" };
export const storageKey = (scope: string) => "fusion.web-node-pairing.v1." + scope;

const messages = {
  https: "Open Fusion over HTTPS to pair a server.",
  address: "Enter an exact HTTPS server address from the owner CLI.",
  code: "That pairing code is wrong or expired.",
  unavailable: "Could not contact the server. Check that it is reachable and allows this web app.",
  unconfirmed: "Pairing could not be confirmed. Check the device list in the owner CLI before trying again.",
  busy: "Too many pairing attempts. Try again later.",
  disconnect: "Could not confirm revocation on the server. Try again when it is reachable.",
  duplicate: "This server already has a pairing here. Disconnect it before pairing again.",
  capacity: "Disconnect a server before adding another.",
  session: "Your browser session changed. Reopen Connected servers.",
  storage: "This browser could not save the pairing.",
  name: "Enter a display name of up to 80 characters.",
  changed: "The saved pairing changed. Reopen Connected servers and try again.",
};

export class WebNodePairingError extends Error {
  readonly reason: keyof typeof messages;

  constructor(reason: keyof typeof messages) {
    super(messages[reason]);
    this.reason = reason;
  }
}

async function boundedJson(response: Response): Promise<unknown> {
  const limit = 8_192;
  if (!/^application\/json(?:\s*;|$)/i.test(response.headers.get("content-type") ?? "") || !response.body) {
    throw new WebNodePairingError("unavailable");
  }
  const reader = response.body.getReader();
  const bytes = new Uint8Array(limit);
  let size = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes.subarray(0, size)));
      if (value.byteLength + size > limit) throw new WebNodePairingError("unavailable");
      bytes.set(value, size);
      size += value.byteLength;
    }
  } finally {
    void reader.cancel().catch(() => undefined);
    reader.releaseLock();
  }
}

async function request(address: string, path: "/node/v1/pair" | "/api/native/v1/handshake" | "/node/v1/pair/revoke", input?: { code: string } | { deviceToken: string }) {
  const validated = origin.parse(address);
  const code = input && "code" in input ? input.code : undefined;
  const response = await fetch(validated + path, {
    method: path === "/api/native/v1/handshake" ? "GET" : "POST",
    headers: code ? { "Content-Type": "application/json" }
      : input && "deviceToken" in input ? { Authorization: "Bearer " + input.deviceToken } : undefined,
    body: code ? JSON.stringify({ code, deviceName: "Fusion Web" }) : undefined,
    mode: "cors",
    credentials: "omit",
    redirect: "error",
    referrerPolicy: "no-referrer",
    cache: "no-store",
    signal: AbortSignal.timeout(5_000),
  });
  if (response.status === 204) return { status: response.status, body: undefined };
  try { return { status: response.status, body: await boundedJson(response) }; }
  catch { return { status: response.status, body: undefined }; }
}

const nodeError = (body: unknown) => errorReply.safeParse(body).data?.error.code;
const revoked = ({ status, body }: Awaited<ReturnType<typeof request>>) => status === 401 && nodeError(body) === "session_revoked";

async function verify(entry: Entry): Promise<PairedServerRow["status"]> {
  if (!entry.device) return "revoked";
  try {
    const reply = await request(entry.origin, "/api/native/v1/handshake", entry.device);
    if (revoked(reply)) return "revoked";
    const status = handshake.safeParse(reply.body);
    if (reply.status === 200 && status.success && status.data.issuer === entry.origin && status.data.nodeId === entry.device.nodeId) return "paired";
  } catch { /* The saved grant is still available for retry. */ }
  return "unavailable";
}

async function revoke(address: string, device: NonNullable<Entry["device"]>) {
  try {
    const reply = await request(address, "/node/v1/pair/revoke", device);
    if (reply.status === 204 || revoked(reply)) return;
  } catch { /* Retain the grant when the node cannot confirm revocation. */ }
  throw new WebNodePairingError("disconnect");
}

async function discardEnrollment(address: string, binding: NonNullable<Entry["device"]>) {
  try { await revoke(address, binding); }
  catch { throw new WebNodePairingError("unconfirmed"); }
}

async function assertScope(scope: string) {
  let reply;
  try {
    const response = await fetch("/api/connected-servers?pairingScope=1", {
      cache: "no-store", redirect: "error", signal: AbortSignal.timeout(5_000),
    });
    if (response.ok) reply = scopeReply.safeParse(await boundedJson(response)).data;
  } catch { /* A session that cannot be checked cannot use the grant. */ }
  if (reply?.pairingScope !== scope) throw new WebNodePairingError("session");
}

function save(scope: string, entries: Entry[]) {
  try { localStorage.setItem(storageKey(scope), JSON.stringify(entries)); }
  catch { throw new WebNodePairingError("storage"); }
}

function withEntries<T>(scope: string, work: (entries: Entry[]) => Promise<T>) {
  if (location.protocol !== "https:" && !(fixture && location.origin.startsWith("http://127.0.0.1:"))) {
    throw new WebNodePairingError("https");
  }
  if (!navigator.locks) throw new WebNodePairingError("storage");
  return navigator.locks.request(storageKey(scope), { signal: AbortSignal.timeout(15_000) }, async () => {
    await assertScope(scope);
    let entries;
    try { entries = entriesSchema.parse(JSON.parse(localStorage.getItem(storageKey(scope)) ?? "[]")); }
    catch { throw new WebNodePairingError("storage"); }
    return work(entries);
  });
}

export async function pairedServers(scope: string): Promise<PairedServerRow[]> {
  return withEntries(scope, async (entries) => {
    const status = await Promise.all(entries.map(verify));
    await assertScope(scope);
    let changed = false;
    const rows = entries.map(({ id, origin, label, device }, index) => {
      if (device && status[index] === "revoked") {
        entries[index] = { id, origin, label };
        changed = true;
      }
      return { id, origin, label, status: status[index] };
    });
    if (changed) save(scope, entries);
    return rows;
  });
}

export async function pairWebNode(scope: string, address: string, rawCode: string): Promise<PairedServerRow> {
  const parsed = origin.safeParse(address.trim());
  if (!parsed.success) throw new WebNodePairingError("address");
  const target = parsed.data;
  const input = rawCode.replace(/[\s-]/g, "");
  if (!pairingCode.test(input)) throw new WebNodePairingError("code");
  const code = input.toUpperCase();

  return withEntries(scope, async (entries) => {
    const previous = entries.find((entry) => entry.origin === target);
    if (previous?.device) throw new WebNodePairingError("duplicate");
    if (entries.length >= maxServers && !previous) throw new WebNodePairingError("capacity");
    save(scope, entries);
    let reply;
    try { reply = await request(target, "/node/v1/pair", { code }); }
    catch { throw new WebNodePairingError("unconfirmed"); }
    if (reply.status === 400 && nodeError(reply.body) === "invalid_grant") throw new WebNodePairingError("code");
    if (reply.status === 429) throw new WebNodePairingError("busy");
    if (reply.status !== 201) throw new WebNodePairingError("unavailable");
    const enrolled = pairReply.safeParse(reply.body);
    if (!enrolled.success || enrolled.data.issuer !== target) {
      const issued = issuedDevice.safeParse(reply.body);
      if (issued.success && issued.data.issuer === target) {
        await discardEnrollment(target, issued.data);
        throw new WebNodePairingError("unavailable");
      }
      throw new WebNodePairingError("unconfirmed");
    }
    const { nodeId, deviceId, deviceToken } = enrolled.data;
    const binding = { nodeId, deviceId, deviceToken };

    try {
      await assertScope(scope);
      const row = {
        id: crypto.randomUUID(),
        origin: target,
        label: previous?.label ?? new URL(target).hostname.slice(0, 80),
      };
      const status = await verify({ ...row, device: binding });
      await assertScope(scope);
      save(scope, [
        ...entries.filter((entry) => entry !== previous),
        status === "revoked" ? row : { ...row, device: binding },
      ]);
      return { ...row, status };
    } catch (error) {
      await discardEnrollment(target, binding);
      throw error;
    }
  });
}

export async function renameWebNode(scope: string, id: string, value: string) {
  const label = name.safeParse(value);
  if (!label.success) throw new WebNodePairingError("name");
  await withEntries(scope, async (entries) => {
    const row = entries.find((entry) => entry.id === id);
    if (!row) throw new WebNodePairingError("changed");
    row.label = label.data;
    await assertScope(scope);
    save(scope, entries);
  });
}

export async function disconnectWebNode(scope: string, id: string) {
  await withEntries(scope, async (entries) => {
    const row = entries.find((entry) => entry.id === id);
    if (!row) throw new WebNodePairingError("changed");
    if (row.device) await revoke(row.origin, row.device);
    await assertScope(scope);
    save(scope, entries.filter((entry) => entry !== row));
  });
}
