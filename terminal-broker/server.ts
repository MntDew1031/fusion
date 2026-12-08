import { createServer } from "node:http";
import { randomUUID } from "node:crypto";
import type { Client, ClientChannel } from "ssh2";
import { WebSocket, WebSocketServer } from "ws";
import { getServerConnection } from "../src/lib/server-connections";
import { getSftp, remotePath, sftpRealpath, withSshClient } from "../src/lib/ssh-client";
import { validatedTerminalCommand } from "../src/lib/terminal-policy";
import { verifyTerminalTicket } from "../src/lib/terminal-ticket";
import { safeWorkspaceRoot } from "../src/lib/workspace-root";
import { webCodeWorkspaceEnabled } from "../src/lib/web-code-workspace";
import { WEB_CODE_WORKSPACE_NOTICE } from "../src/lib/web-companion-copy";

const PORT = Number(process.env.FUSION_TERMINAL_PORT ?? 3001);
const MAX_SESSIONS = 4;
const MAX_OUTPUT_BYTES = 512_000;
const RECONNECT_MS = 30_000;

type ClientMessage =
  | { type: "run"; command: string; cwd: string; cols: number; rows: number }
  | { type: "resize"; cols: number; rows: number }
  | { type: "interrupt" }
  | { type: "close" }
  | { type: "ping" };

type RunningProcess = {
  resize(cols: number, rows: number): void;
  interrupt(): void;
  close(): void;
};

type Session = {
  id: string;
  ownerId: string;
  connectionId: string;
  workspaceRoot: string;
  socket: WebSocket | null;
  process: RunningProcess | null;
  busy: boolean;
  outputBytes: number;
  outputSequence: number;
  outputEvents: Array<{ sequence: number; stream: "stdout" | "stderr"; data: string }>;
  reconnectTimer: NodeJS.Timeout | null;
};

const sessions = new Map<string, Session>();
const usedNonces = new Map<string, number>();

function send(session: Session, payload: object) {
  if (session.socket?.readyState === WebSocket.OPEN) session.socket.send(JSON.stringify(payload));
}

function boundedDimension(value: number, fallback: number, max: number) {
  return Number.isInteger(value) ? Math.max(2, Math.min(max, value)) : fallback;
}

function appendOutput(session: Session, stream: "stdout" | "stderr", data: string) {
  if (!data || session.outputBytes >= MAX_OUTPUT_BYTES) return;
  const remaining = MAX_OUTPUT_BYTES - session.outputBytes;
  const chunk = Buffer.from(data).subarray(0, remaining).toString("utf8");
  session.outputBytes += Buffer.byteLength(chunk);
  session.outputSequence += 1;
  const event = { sequence: session.outputSequence, stream, data: chunk };
  session.outputEvents.push(event);
  send(session, { type: "output", ...event });
  if (session.outputBytes >= MAX_OUTPUT_BYTES) send(session, { type: "truncated", maxBytes: MAX_OUTPUT_BYTES });
}

function destroySession(session: Session) {
  if (session.reconnectTimer) clearTimeout(session.reconnectTimer);
  session.process?.close();
  const socket = session.socket;
  session.socket = null;
  socket?.close();
  sessions.delete(session.id);
}

function finishProcess(session: Session, exitCode: number, signal?: number) {
  session.process = null;
  session.busy = false;
  send(session, { type: "exit", exitCode, signal: signal ?? null });
}

function openRemoteExec(client: Client, command: string, cwd: string, cols: number, rows: number) {
  return new Promise<ClientChannel>((resolve, reject) => {
    client.exec(`cd '${cwd.replaceAll("'", `'"'"'`)}' && ${command}`, { pty: { cols, rows, term: "xterm-256color" } }, (error, stream) => error ? reject(error) : resolve(stream));
  });
}

async function startRemoteProcess(session: Session, commandLine: string, cwd: string, cols: number, rows: number) {
  const connection = await getServerConnection(session.ownerId, session.connectionId);
  const { executable, args, command } = validatedTerminalCommand(commandLine);
  const quoted = [executable, ...args].map((value) => `'${value.replaceAll("'", `'"'"'`)}'`).join(" ");
  void withSshClient(connection, false, async (client) => {
    const sftp = await getSftp(client);
    const baseRoot = await sftpRealpath(sftp, connection.rootPath);
    const workspaceRoot = safeWorkspaceRoot(session.workspaceRoot);
    const root = workspaceRoot === "." ? baseRoot : await sftpRealpath(sftp, remotePath(baseRoot, workspaceRoot));
    if (root !== baseRoot && !root.startsWith(`${baseRoot}/`)) throw new Error("The terminal workspace root escaped the configured workspace.");
    const relativeCwd = cwd === "." ? "." : cwd;
    const resolvedCwd = await sftpRealpath(sftp, remotePath(root, relativeCwd));
    if (resolvedCwd !== root && !resolvedCwd.startsWith(`${root}/`)) throw new Error("The command working directory must stay inside the workspace.");
    const stream = await openRemoteExec(client, quoted, resolvedCwd, cols, rows);
    stream.on("data", (data: Buffer) => appendOutput(session, "stdout", data.toString("utf8")));
    stream.stderr.on("data", (data: Buffer) => appendOutput(session, "stderr", data.toString("utf8")));
    stream.on("exit", (code: number | null, signal: string | null) => finishProcess(session, code ?? 1, signal ? 1 : undefined));
    session.process = {
      resize: (nextCols, nextRows) => stream.setWindow(nextRows, nextCols, 0, 0),
      interrupt: () => stream.write("\x03"),
      close: () => stream.close(),
    };
    send(session, { type: "started", command, cwd, sessionId: session.id });
    await new Promise<void>((resolve) => stream.once("close", () => {
      if (session.process) finishProcess(session, 1);
      resolve();
    }));
  }).catch((error) => {
    session.process?.close();
    session.process = null;
    session.busy = false;
    send(session, { type: "error", message: error instanceof Error ? error.message : "The SSH terminal failed." });
  });
}

async function handleMessage(session: Session, raw: string) {
  let message: ClientMessage;
  try { message = JSON.parse(raw) as ClientMessage; }
  catch { throw new Error("The terminal message is invalid."); }
  if (message.type === "ping") { send(session, { type: "pong" }); return; }
  if (message.type === "close") { destroySession(session); return; }
  if (message.type === "interrupt") { session.process?.interrupt(); return; }
  if (message.type === "resize") {
    session.process?.resize(boundedDimension(message.cols, 80, 320), boundedDimension(message.rows, 24, 120));
    return;
  }
  if (message.type !== "run" || session.busy) throw new Error(session.busy ? "A command is already running in this terminal." : "The terminal action is invalid.");
  session.outputBytes = 0;
  session.outputSequence = 0;
  session.outputEvents = [];
  const cols = boundedDimension(message.cols, 80, 320);
  const rows = boundedDimension(message.rows, 24, 120);
  session.busy = true;
  try {
    await startRemoteProcess(session, message.command, message.cwd, cols, rows);
  } catch (error) {
    session.busy = false;
    throw error;
  }
}

const server = createServer((request, response) => {
  if (request.url === "/healthz") {
    response.writeHead(200, { "Content-Type": "application/json", "Cache-Control": "no-store" });
    response.end(JSON.stringify({ ready: true, sessions: sessions.size }));
    return;
  }
  response.writeHead(404).end();
});
const sockets = new WebSocketServer({ noServer: true, maxPayload: 16_000, perMessageDeflate: false });

server.on("upgrade", (request, socket, head) => {
  try {
    const url = new URL(request.url ?? "/", `http://${request.headers.host ?? "localhost"}`);
    if (url.pathname !== "/terminal-socket") throw new Error("Unknown terminal endpoint.");
    if (!webCodeWorkspaceEnabled()) {
      socket.end(`HTTP/1.1 404 Not Found\r\nConnection: close\r\nCache-Control: no-store\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n${WEB_CODE_WORKSPACE_NOTICE}`);
      return;
    }
    const ticket = verifyTerminalTicket(url.searchParams.get("ticket") ?? "");
    const now = Date.now();
    for (const [nonce, expiresAt] of usedNonces) if (expiresAt <= now) usedNonces.delete(nonce);
    const reconnectId = url.searchParams.get("sessionId");
    const cursor = Math.max(0, Number(url.searchParams.get("cursor") ?? 0) || 0);
    const existing = reconnectId ? sessions.get(reconnectId) : undefined;
    if (usedNonces.has(ticket.nonce)) throw new Error("The terminal ticket was already used.");
    if (existing) {
      if (existing.ownerId !== ticket.ownerId || existing.connectionId !== ticket.connectionId || existing.workspaceRoot !== ticket.workspaceRoot) throw new Error("The terminal session does not belong to this workspace.");
    } else {
      if ([...sessions.values()].filter((session) => session.ownerId === ticket.ownerId).length >= MAX_SESSIONS) throw new Error("Close another terminal session before opening a new one.");
    }
    usedNonces.set(ticket.nonce, ticket.expiresAt);
    sockets.handleUpgrade(request, socket, head, (webSocket) => {
      const session = existing ?? { id: randomUUID(), ownerId: ticket.ownerId, connectionId: ticket.connectionId, workspaceRoot: ticket.workspaceRoot, socket: null, process: null, busy: false, outputBytes: 0, outputSequence: 0, outputEvents: [], reconnectTimer: null };
      if (session.reconnectTimer) clearTimeout(session.reconnectTimer);
      session.reconnectTimer = null;
      session.socket?.close();
      session.socket = webSocket;
      sessions.set(session.id, session);
      send(session, { type: "ready", sessionId: session.id, reconnecting: Boolean(existing), running: session.busy });
      if (existing) {
        for (const event of session.outputEvents) if (event.sequence > cursor) send(session, { type: "output", ...event, replay: true });
      }
      webSocket.on("message", (data) => void handleMessage(session, data.toString()).catch((error) => send(session, { type: "error", message: error instanceof Error ? error.message : "The terminal action failed." })));
      webSocket.on("close", () => {
        if (session.socket !== webSocket) return;
        session.socket = null;
        session.reconnectTimer = setTimeout(() => destroySession(session), RECONNECT_MS);
      });
    });
  } catch (error) {
    socket.write(`HTTP/1.1 401 Unauthorized\r\nConnection: close\r\nContent-Type: text/plain\r\n\r\n${error instanceof Error ? error.message : "Terminal authorization failed."}`);
    socket.destroy();
  }
});

server.listen(PORT, "0.0.0.0", () => console.log(`Fusion terminal broker listening on ${PORT}`));
