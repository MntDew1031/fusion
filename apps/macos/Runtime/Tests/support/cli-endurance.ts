import { spawn, type ChildProcess } from "node:child_process";
import { randomBytes } from "node:crypto";
import { createServer, type Server, type IncomingMessage, type ServerResponse } from "node:http";
import {
  NATIVE_RUNTIME_SECRET_ENV,
  NATIVE_RUNTIME_PROTOCOL,
  NATIVE_RUNTIME_VERSION,
  BoundedJsonLineDecoder,
  createAuthenticationProof,
  deriveSessionKey,
  createAuthenticatedRequestFrame,
  decodeAuthenticatedResponseFrame,
} from "../../protocol";

export const CANARY_CLI_SECRETS = Object.freeze({
  API_KEY: "CANARY_CLI_SECRET_API_KEY_0x12345678",
  AUTH_HEADER: "Bearer CANARY_CLI_SECRET_API_KEY_0x12345678",
});

export class CliEnduranceMockServer {
  private server: Server | null = null;
  private attemptCount = 0;
  private verifiedAuth = 0;
  private mismatchAuth = 0;
  private listeningPort = 0;

  private readonly holdResponses: boolean;
  constructor(holdResponses = false) { this.holdResponses = holdResponses; }

  get port(): number {
    return this.listeningPort;
  }

  get baseUrl(): string {
    return `http://127.0.0.1:${this.listeningPort}/v1`;
  }

  get httpAttemptCount(): number {
    return this.attemptCount;
  }

  get authVerificationStats(): { verified: number; mismatches: number } {
    return {
      verified: this.verifiedAuth,
      mismatches: this.mismatchAuth,
    };
  }

  async start(): Promise<void> {
    this.server = createServer((req: IncomingMessage, res: ServerResponse) => {
      this.handleRequest(req, res);
    });

    await new Promise<void>((resolve, reject) => {
      this.server?.once("error", reject);
      this.server?.listen(0, "127.0.0.1", () => {
        const addr = this.server?.address();
        if (addr && typeof addr === "object") {
          this.listeningPort = addr.port;
          resolve();
        } else {
          reject(new Error("Failed to obtain server address"));
        }
      });
    });
  }

  private handleRequest(req: IncomingMessage, res: ServerResponse): void {
    this.attemptCount += 1;
    const currentAttempt = this.attemptCount;

    // Check authorization header against expected canary
    const authHeader = req.headers["authorization"];
    if (authHeader === CANARY_CLI_SECRETS.AUTH_HEADER) {
      this.verifiedAuth += 1;
    } else {
      this.mismatchAuth += 1;
    }

    req.resume();
    req.on("end", () => {
      if (this.holdResponses) return;
      // Build unique deterministic response text per generation step
      const uniqueText = `CLI generation ${currentAttempt} accepted`;
      res.writeHead(200, {
        "content-type": "text/event-stream",
        "cache-control": "no-cache",
        connection: "close",
      });

      // Emit text chunk
      const chunk1 = {
        id: `chatcmpl_cli_${currentAttempt}`,
        object: "chat.completion.chunk",
        created: 1,
        model: "fixture-model",
        choices: [
          {
            index: 0,
            delta: { content: uniqueText },
            finish_reason: null,
          },
        ],
      };
      res.write(`data: ${JSON.stringify(chunk1)}\n\n`);

      // Emit stop chunk
      const chunk2 = {
        id: `chatcmpl_cli_${currentAttempt}`,
        object: "chat.completion.chunk",
        created: 1,
        model: "fixture-model",
        choices: [
          {
            index: 0,
            delta: {},
            finish_reason: "stop",
          },
        ],
      };
      res.write(`data: ${JSON.stringify(chunk2)}\n\n`);
      res.write("data: [DONE]\n\n");
      res.end();
    });
  }

  async close(): Promise<void> {
    if (!this.server) return;
    const server = this.server;
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("HTTP fixture did not close")), 5000);
      server.close((error) => {
        clearTimeout(timer);
        if (error) reject(error); else resolve();
      });
      server.closeAllConnections();
    });
    this.server = null;
  }
}

export type GenerationResponse = {
  terminal: Record<string, unknown>;
  deltas: string[];
  text: string;
};

export class AuthenticatedCliChild {
  readonly child: ChildProcess;
  private readonly secret: Buffer;
  private decoder = new BoundedJsonLineDecoder(262144);
  private sessionKey: Buffer | null = null;
  private sessionId = "";
  private sequence = 0;
  private responseSequence = 0;
  private stderrOutput = "";
  private closed = false;
  private failure: Error | null = null;
  private failHandshake: ((error: Error) => void) | null = null;
  private exitPromise: Promise<{ code: number | null; signal: NodeJS.Signals | null }>;
  private pendingResolvers = new Map<string, {
    resolve: (value: GenerationResponse) => void;
    reject: (error: Error) => void;
    deltas: string[];
    accepted: boolean;
    timer: NodeJS.Timeout;
  }>();

  private constructor(child: ChildProcess, secret: Buffer) {
    this.child = child;
    this.secret = secret;
    this.child.stderr?.setEncoding("utf8").on("data", (chunk: string) => {
      this.stderrOutput = (this.stderrOutput + chunk).slice(-65536);
    });
    this.child.on("error", () => this.fail(new Error("CLI process error")));
    this.child.stdin?.on("error", () => this.fail(new Error("CLI stdin error")));
    this.child.stdout?.on("error", () => this.fail(new Error("CLI stdout error")));
    this.child.stdout?.on("end", () => {
      if (this.decoder.end().length) this.fail(new Error("Incomplete CLI response at EOF"));
    });
    this.exitPromise = new Promise((resolve) => {
      this.child.once("close", (code, signal) => {
        this.closed = true;
        if (this.pendingResolvers.size || this.failHandshake) {
          this.fail(new Error("CLI closed before pending work completed"));
        }
        this.secret.fill(0);
        this.sessionKey?.fill(0);
        resolve({ code, signal });
      });
    });
  }

  get stderr(): string { return this.stderrOutput; }
  get isClosed(): boolean { return this.closed; }
  get pendingCount(): number { return this.pendingResolvers.size; }

  private fail(error: Error): void {
    this.failure ??= error;
    this.failHandshake?.(error);
    for (const pending of this.pendingResolvers.values()) {
      clearTimeout(pending.timer);
      pending.reject(error);
    }
    this.pendingResolvers.clear();
  }

  static async spawn(options: {
    repositoryRoot: string;
    cliPath: string;
    loaderPath: string;
    preloadPath?: string;
    fixturePort?: number;
    handshakeTimeoutMs?: number;
    // Test observer receives the original child, never a substitute join witness.
    observeSpawn?: (child: ChildProcess) => void;
  }): Promise<AuthenticatedCliChild> {
    const secret = randomBytes(32);
    const child = spawn(process.execPath, [
      "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON",
      "--experimental-strip-types",
      `--import=${options.loaderPath}`,
      ...(options.preloadPath ? [`--import=${options.preloadPath}`] : []),
      options.cliPath,
    ], {
      cwd: options.repositoryRoot,
      env: { ...process.env, [NATIVE_RUNTIME_SECRET_ENV]: secret.toString("base64url"),
        ...(options.fixturePort ? { FUSION_CLI_TEST_FIXTURE_PORT: String(options.fixturePort) } : {}) },
      stdio: ["pipe", "pipe", "pipe"],
    });
    const instance = new AuthenticatedCliChild(child, secret);
    try {
      options.observeSpawn?.(child);
      await instance.authenticate(options.handshakeTimeoutMs ?? 5000);
      return instance;
    } catch (error) {
      // Ownership exists before authentication; failed setup must join too.
      await instance.terminateAndJoin();
      throw error;
    }
  }

  private authenticate(timeoutMs: number): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => this.fail(new Error("CLI handshake timed out")), timeoutMs);
      this.failHandshake = (error) => {
        clearTimeout(timer);
        this.failHandshake = null;
        reject(error);
      };
      this.child.stdout?.on("data", (bytes: Buffer) => {
        try {
          for (const line of this.decoder.feed(bytes)) {
            if (line.type !== "line") throw new Error("Invalid CLI frame");
            const frame = JSON.parse(line.value);
            if (frame.type === "challenge" && !this.sessionKey) {
              const nonce = randomBytes(32).toString("base64url");
              this.sessionKey = deriveSessionKey(this.secret, frame.childNonce, nonce);
              this.write({
                protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION,
                type: "authenticate", requestId: "auth_cli", clientNonce: nonce,
                proof: createAuthenticationProof(this.secret, "auth_cli", frame.childNonce, nonce),
              });
            } else if (this.sessionKey) {
              this.sessionId ||= frame.sessionId;
              const decoded = decodeAuthenticatedResponseFrame(this.sessionKey, this.sessionId, frame);
              if (decoded.sequence !== ++this.responseSequence) throw new Error("CLI response sequence mismatch");
              const payload = decoded.payload;
              if (payload.type === "ready" && this.failHandshake) {
                clearTimeout(timer);
                this.failHandshake = null;
                this.secret.fill(0);
                resolve();
              } else {
                this.routeResponsePayload(payload);
              }
            } else throw new Error("CLI response before challenge");
          }
        } catch {
          // Do not include raw frames or parser errors containing secrets.
          this.fail(new Error("Invalid CLI response"));
        }
      });
    });
  }

  private write(frame: unknown): void {
    if (!this.child.stdin?.writable) { this.fail(new Error("CLI stdin unavailable")); return; }
    this.child.stdin.write(JSON.stringify(frame) + "\n", (error) => {
      if (error) this.fail(new Error("CLI write failed"));
    });
  }

  private routeResponsePayload(payload: Record<string, unknown>): void {
    const requestId = payload.requestId as string;
    const resolver = this.pendingResolvers.get(requestId);
    if (!resolver) throw new Error("Unowned CLI response");
    if (payload.type === "accepted" && !resolver.accepted) {
      resolver.accepted = true;
    } else if (payload.type === "delta" && typeof payload.text === "string") {
      resolver.deltas.push(payload.text);
    } else if (payload.type === "result" || payload.type === "failure") {
      clearTimeout(resolver.timer);
      this.pendingResolvers.delete(requestId);
      resolver.resolve({ terminal: payload, deltas: [...resolver.deltas],
        text: typeof payload.text === "string" ? payload.text : resolver.deltas.join("") });
    } else throw new Error("Unexpected CLI response kind");
  }

  async sendGenerate(requestId: string, prompt: string, baseUrl: string, apiKey: string,
    timeoutMs = 5000, providerKind: "ollama" | "llamacpp" | "litellm" | "openai" | "openrouter" | "custom" = "litellm",
    providerExtras: Record<string, unknown> = {}): Promise<GenerationResponse> {
    if (this.failure) throw this.failure;
    if (!this.sessionKey || !this.sessionId || this.closed) throw new Error("CLI unavailable");
    if (this.pendingResolvers.has(requestId)) throw new Error("Duplicate fixture request ID");
    return new Promise<GenerationResponse>((resolve, reject) => {
      const timer = setTimeout(() => this.fail(new Error("CLI generation timed out")), timeoutMs);
      this.pendingResolvers.set(requestId, { resolve, reject, deltas: [], accepted: false, timer });
      try {
        this.write(createAuthenticatedRequestFrame(this.sessionKey!, this.sessionId, ++this.sequence, {
          type: "generate", requestId, prompt, history: [],
          provider: { kind: providerKind, providerId: providerKind, modelId: "fixture-model", baseUrl, apiKey, ...providerExtras },
          maxOutputTokens: 128,
        }));
      } catch { this.fail(new Error("CLI request encoding failed")); }
    });
  }

  closeStdin(): void {
    if (this.child.stdin?.writable && !this.child.stdin.destroyed) this.child.stdin.end();
  }

  async terminateAndJoin(): Promise<void> {
    if (!this.closed) this.child.kill("SIGKILL");
    // A kill request is not proof of exit. Always observe the original close event.
    await this.awaitClose(5000);
  }

  private async awaitClose(timeoutMs: number): Promise<{ code: number | null; signal: NodeJS.Signals | null }> {
    let timer: NodeJS.Timeout | undefined;
    try {
      return await Promise.race([this.exitPromise, new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(new Error("CLI close was not observed")), timeoutMs);
      })]);
    } finally { if (timer) clearTimeout(timer); }
  }

  async join(timeoutMs = 5000): Promise<{ code: number | null; signal: NodeJS.Signals | null; stderr: string }> {
    this.closeStdin();
    let result: { code: number | null; signal: NodeJS.Signals | null };
    try {
      result = await this.awaitClose(timeoutMs);
    } catch {
      await this.terminateAndJoin();
      throw new Error("CLI required SIGKILL; original close observed");
    }
    if (this.failure) throw this.failure;
    return { ...result, stderr: this.stderrOutput };
  }
}
