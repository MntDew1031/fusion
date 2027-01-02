import { omitOllamaStatusRoute } from "./ollama-status-fixture.ts";
import { createServer, type Server, type IncomingMessage, type ServerResponse } from "node:http";
import type { Socket } from "node:net";
import type { EnduranceScenario } from "./endurance-oracle";

export const ENDURANCE_SECRETS = Object.freeze({
  API_KEY: "ENDURANCE_SECRET_API_KEY_LOCAL_0xCAFE",
  AUTH_HEADER: "Bearer ENDURANCE_SECRET_API_KEY_LOCAL_0xCAFE",
  BODY_ERROR: "ENDURANCE_SECRET_INTERNAL_DB_ERROR_0xDEADBEEF",
  BUFFER_RESIDUE: "ENDURANCE_SECRET_RAW_SOCKET_BUFFER_0xBAAD",
});

export type ServerScenarioHandler = {
  scenario: EnduranceScenario;
  requestId: string;
  onSocketClosed?: () => void;
};

export class EnduranceMockServer {
  private server: Server | null = null;
  private activeSockets = new Set<Socket>();
  private nextScenarioHandler: ServerScenarioHandler | null = null;
  private scenarioMap = new Map<string, ServerScenarioHandler>();
  private requestArrivals = new Map<string, () => void>();
  private arrivedRequests = new Set<string>();
  private attemptsByRequestId = new Map<string, number>();
  private authHeaderVerifiedCount = 0;
  private authHeaderMismatchCount = 0;
  private requestCount = 0;
  private port = 0;

  get totalRequestsHandled(): number {
    return this.requestCount;
  }

  get activeSocketCount(): number {
    return this.activeSockets.size;
  }

  get authVerificationStats() {
    return {
      verified: this.authHeaderVerifiedCount,
      mismatches: this.authHeaderMismatchCount,
    };
  }

  get baseUrl(): string {
    if (!this.port) throw new Error("Server not running");
    return `http://127.0.0.1:${this.port}/v1`;
  }

  getAttemptsForRequest(requestId: string): number {
    return this.attemptsByRequestId.get(requestId) ?? 0;
  }

  async start(): Promise<string> {
    if (this.server) return this.baseUrl;

    this.server = createServer((req, res) => this.handleRequest(req, res));
    this.server.on("connection", (socket) => {
      this.activeSockets.add(socket);
      socket.once("close", () => {
        this.activeSockets.delete(socket);
      });
    });

    await new Promise<void>((resolve, reject) => {
      this.server!.listen(0, "127.0.0.1", () => {
        const address = this.server!.address();
        if (!address || typeof address !== "object") {
          reject(new Error("Failed to get server port"));
          return;
        }
        this.port = address.port;
        resolve();
      });
    });

    return this.baseUrl;
  }

  reset(): void {
    this.nextScenarioHandler = null;
    this.scenarioMap.clear();
    this.requestArrivals.clear();
    this.arrivedRequests.clear();
    this.attemptsByRequestId.clear();
    this.authHeaderVerifiedCount = 0;
    this.authHeaderMismatchCount = 0;
    this.requestCount = 0;
  }

  setNextScenario(handler: ServerScenarioHandler): void {
    this.nextScenarioHandler = handler;
    this.scenarioMap.set(handler.requestId, handler);
  }

  private handleRequest(req: IncomingMessage, res: ServerResponse): void {
    if (omitOllamaStatusRoute(req, res)) return;
    this.requestCount += 1;
    const chunks: Buffer[] = [];
    req.resume();

    // Verify expected Authorization header from client
    const authHeader = req.headers["authorization"];
    if (authHeader === ENDURANCE_SECRETS.AUTH_HEADER) {
      this.authHeaderVerifiedCount += 1;
    } else {
      this.authHeaderMismatchCount += 1;
    }

    const handler = this.nextScenarioHandler || {
      scenario: "single_delta_streaming" as EnduranceScenario,
      requestId: "unknown",
    };

    const socket = res.socket;
    let cleanupDone = false;
    const notifyCleaned = () => {
      if (!cleanupDone) {
        cleanupDone = true;
        handler.onSocketClosed?.();
      }
    };

    if (socket) {
      socket.once("close", notifyCleaned);
    }
    res.once("close", () => {
      if (!res.writableEnded && !res.destroyed) {
        res.destroy();
      }
    });

    req.on("data", (chunk) => chunks.push(Buffer.from(chunk)));
    req.on("end", () => {
      let bodyRequestId: string | undefined;
      try {
        const raw = Buffer.concat(chunks).toString("utf8");
        const parsed = JSON.parse(raw);
        if (typeof parsed.model === "string" && parsed.model.includes("__")) {
          bodyRequestId = parsed.model.split("__")[1];
        }
      } catch {}

      const effectiveId = bodyRequestId || handler.requestId;
      this.attemptsByRequestId.set(
        effectiveId,
        (this.attemptsByRequestId.get(effectiveId) ?? 0) + 1,
      );
      this.arrivedRequests.add(effectiveId);

      const matchedHandler = (bodyRequestId && this.scenarioMap.get(bodyRequestId)) || handler;

      const resolveArrival = this.requestArrivals.get(effectiveId);
      if (resolveArrival) {
        this.requestArrivals.delete(effectiveId);
        resolveArrival();
      }
      this.executeScenario(matchedHandler, req, res);
    });
  }

  private executeScenario(
    handler: ServerScenarioHandler,
    req: IncomingMessage,
    res: ServerResponse,
  ): void {
    const socket = res.socket;

    switch (handler.scenario) {
      case "single_delta_streaming": {
        res.writeHead(200, {
          "content-type": "text/event-stream",
          "cache-control": "no-cache",
          connection: "close",
        });
        this.writeDelta(res, "Atomic response content.", "stop");
        res.end("data: [DONE]\n\n");
        break;
      }

      case "streaming_deltas": {
        res.writeHead(200, {
          "content-type": "text/event-stream",
          "cache-control": "no-cache",
          connection: "close",
        });
        const deltas = ["Alpha ", "Bravo ", "Charlie ", "Delta ", "Echo."];
        for (let i = 0; i < deltas.length; i++) {
          this.writeDelta(res, deltas[i], i === deltas.length - 1 ? "stop" : null);
        }
        res.end("data: [DONE]\n\n");
        break;
      }

      case "long_response_stream": {
        res.writeHead(200, {
          "content-type": "text/event-stream",
          "cache-control": "no-cache",
          connection: "close",
        });
        for (let i = 0; i < 24; i++) {
          this.writeDelta(res, `Segment-${i.toString().padStart(2, "0")} `, null);
        }
        this.writeDelta(res, "Final segment.", "stop");
        res.end("data: [DONE]\n\n");
        break;
      }

      case "http_413_context_overflow": {
        res.writeHead(413, { "content-type": "application/json", connection: "close" });
        res.end(JSON.stringify({
          error: {
            message: `Context window overflow error: ${ENDURANCE_SECRETS.BODY_ERROR}`,
            type: "invalid_request_error",
            code: "context_length_exceeded",
          },
        }));
        break;
      }

      case "http_400_structural_overflow": {
        res.writeHead(400, { "content-type": "application/json", connection: "close" });
        res.end(JSON.stringify({
          error: {
            message: `llama.cpp prompt exceeded context budget: ${ENDURANCE_SECRETS.BODY_ERROR}`,
            code: "context_length_exceeded",
          },
        }));
        break;
      }

      case "http_422_structural_overflow": {
        res.writeHead(422, { "content-type": "application/json", connection: "close" });
        res.end(JSON.stringify({
          error: {
            message: `Ollama prompt token length exceeds allowable sequence: ${ENDURANCE_SECRETS.BODY_ERROR}`,
            type: "prompt_too_long",
          },
        }));
        break;
      }

      case "http_400_generic_rejection": {
        res.writeHead(400, { "content-type": "application/json", connection: "close" });
        res.end(JSON.stringify({
          error: {
            message: `Invalid temperature parameter: ${ENDURANCE_SECRETS.BODY_ERROR}`,
            code: "invalid_parameter",
          },
        }));
        break;
      }

      case "cancel_before_first_response": {
        // Hold connection without responding until client aborts; verify clean socket termination
        break;
      }

      case "cancel_after_partial_stream": {
        res.writeHead(200, {
          "content-type": "text/event-stream",
          "cache-control": "no-cache",
          connection: "close",
        });
        this.writeDelta(res, "Stream started before cancel... ", null);
        // Client aborts upon first delta; verify prompt socket close
        break;
      }

      case "timeout": {
        // Server stalls; do not send headers or data, forcing client timeout
        break;
      }

      case "connection_reset": {
        if (socket && !socket.destroyed) {
          socket.destroy(new Error(ENDURANCE_SECRETS.BUFFER_RESIDUE));
        } else {
          res.destroy();
        }
        break;
      }

      case "malformed_response_payload": {
        res.writeHead(200, { "content-type": "text/event-stream", connection: "close" });
        res.write(`data: {broken_json_chunk: ${ENDURANCE_SECRETS.BODY_ERROR}\n\n`);
        res.end();
        break;
      }

      case "partial_deltas_then_failure": {
        res.writeHead(200, {
          "content-type": "text/event-stream",
          "cache-control": "no-cache",
          connection: "close",
        });
        this.writeDelta(res, "Partial delta 1. ", null);
        this.writeDelta(res, "Partial delta 2. ", null);
        setTimeout(() => {
          if (socket && !socket.destroyed) {
            socket.destroy(new Error(ENDURANCE_SECRETS.BUFFER_RESIDUE));
          } else {
            res.destroy();
          }
        }, 5);
        break;
      }

      case "recovery_success":
      case "reconnect_clean": {
        res.writeHead(200, {
          "content-type": "text/event-stream",
          "cache-control": "no-cache",
          connection: "close",
        });
        this.writeDelta(res, `Recovery successful for ${handler.requestId}. `, null);
        this.writeDelta(res, "Clean state verified.", "stop");
        res.end("data: [DONE]\n\n");
        break;
      }
    }
  }

  private writeDelta(res: ServerResponse, text: string, finishReason: string | null): void {
    const chunk = {
      id: "endurance-chunk",
      object: "chat.completion.chunk",
      created: 1,
      model: "fixture-model",
      choices: [{
        index: 0,
        delta: text ? { content: text } : {},
        finish_reason: finishReason,
      }],
      ...(finishReason ? { usage: { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 } } : {}),
    };
    res.write(`data: ${JSON.stringify(chunk)}\n\n`);
  }

  async waitForRequestArrival(requestId: string, timeoutMs = 2_000): Promise<void> {
    if (this.arrivedRequests.has(requestId)) return;
    return new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.requestArrivals.delete(requestId);
        reject(new Error(`Timed out waiting for arrival of request ${requestId}`));
      }, timeoutMs);
      this.requestArrivals.set(requestId, () => {
        clearTimeout(timer);
        resolve();
      });
    });
  }

  /**
   * Observation-only natural settlement check.
   * Throws if active sockets do not drain naturally; does NOT force-destroy any socket.
   */
  async waitForNaturalSocketSettlement(timeoutMs = 2_000): Promise<{
    activeSockets: number;
    totalRequestsHandled: number;
  }> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      if (this.activeSockets.size === 0) break;
      await new Promise((resolve) => setTimeout(resolve, 15));
    }
    if (this.activeSockets.size > 0) {
      throw new Error(`Natural socket settlement failed: ${this.activeSockets.size} active TCP sockets remained open!`);
    }
    return {
      activeSockets: this.activeSockets.size,
      totalRequestsHandled: this.requestCount,
    };
  }

  async close(): Promise<void> {
    if (!this.server) return;
    const remaining = this.activeSockets.size;
    if (remaining > 0) {
      throw new Error(`Resource leak detected: ${remaining} sockets were still open when server.close() was called!`);
    }
    await new Promise<void>((resolve, reject) => {
      this.server!.close((err) => (err ? reject(err) : resolve()));
    });
    this.server = null;
  }

  async forceCleanup(): Promise<void> {
    for (const socket of this.activeSockets) {
      try { socket.destroy(); } catch {}
    }
    this.activeSockets.clear();
    if (this.server) {
      await new Promise<void>((resolve) => this.server!.close(() => resolve()));
      this.server = null;
    }
  }
}
