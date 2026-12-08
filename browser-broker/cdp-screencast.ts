export interface BrowserCdpScreencastFrame {
  readonly data: Uint8Array;
  readonly mimeType: "image/jpeg" | "image/png";
  readonly sessionId: number;
  readonly metadata: Readonly<Record<string, unknown>>;
  ack(): void;
}

export interface BrowserCdpSocket {
  readonly readyState: number;
  addEventListener(type: "open" | "message" | "close" | "error", listener: (event: unknown) => void): void;
  removeEventListener(type: "open" | "message" | "close" | "error", listener: (event: unknown) => void): void;
  send(data: string): void;
  close(code?: number, reason?: string): void;
}

export interface BrowserCdpScreencastOptions {
  readonly webSocketUrl: string;
  readonly signal: AbortSignal;
  readonly format?: "jpeg" | "png";
  readonly quality?: number;
  readonly maxWidth?: number;
  readonly maxHeight?: number;
  readonly everyNthFrame?: number;
  readonly socketFactory?: (url: string) => BrowserCdpSocket;
}

type CdpCommandResult = {
  readonly id?: number;
  readonly method?: string;
  readonly params?: unknown;
  readonly result?: unknown;
  readonly error?: { readonly message?: string };
};

type PendingCommand = {
  readonly resolve: (value: unknown) => void;
  readonly reject: (error: Error) => void;
};

type FrameWaiter = {
  readonly resolve: (frame: BrowserCdpScreencastFrame) => void;
  readonly reject: (error: Error) => void;
};

const SOCKET_OPEN = 1;

function validatedWebSocketUrl(raw: string) {
  const url = new URL(raw);
  if ((url.protocol !== "ws:" && url.protocol !== "wss:") || url.username || url.password || url.hash) {
    throw new Error("The browser CDP target must be a credential-free WebSocket URL.");
  }
  return url.toString();
}

function boundedInteger(value: number | undefined, fallback: number, minimum: number, maximum: number) {
  if (!Number.isFinite(value)) return fallback;
  return Math.max(minimum, Math.min(maximum, Math.round(value ?? fallback)));
}

function messageText(event: unknown) {
  if (!event || typeof event !== "object" || !("data" in event)) return "";
  const data = (event as { data?: unknown }).data;
  return typeof data === "string" ? data : "";
}

function nativeSocketFactory(url: string): BrowserCdpSocket {
  if (typeof WebSocket !== "function") throw new Error("The browser broker runtime does not provide WebSocket support.");
  return new WebSocket(url) as BrowserCdpSocket;
}

/**
 * A single-target Chromium screencast transport. CDP sends one frame and waits
 * for Page.screencastFrameAck; callers therefore control production by calling
 * frame.ack() only after the downstream response has accepted the image.
 */
export class BrowserCdpScreencast {
  private readonly socket: BrowserCdpSocket;
  private readonly signal: AbortSignal;
  private readonly format: "jpeg" | "png";
  private readonly quality: number;
  private readonly maxWidth: number;
  private readonly maxHeight: number;
  private readonly everyNthFrame: number;
  private readonly commands = new Map<number, PendingCommand>();
  private readonly waiters: FrameWaiter[] = [];
  private nextCommandId = 1;
  private pendingFrame: BrowserCdpScreencastFrame | undefined;
  private closedError: Error | undefined;
  private started = false;

  constructor(options: BrowserCdpScreencastOptions) {
    this.signal = options.signal;
    this.format = options.format ?? "jpeg";
    this.quality = boundedInteger(options.quality, 70, 20, 95);
    this.maxWidth = boundedInteger(options.maxWidth, 1_920, 320, 3_840);
    this.maxHeight = boundedInteger(options.maxHeight, 1_080, 240, 2_160);
    // A remote coding workbench does not benefit from a 60 fps raster stream.
    // Capping Chromium near 12 fps prevents animated pages from monopolizing
    // the tunnel and main thread while preserving responsive scrolling.
    this.everyNthFrame = boundedInteger(options.everyNthFrame, 5, 1, 6);
    this.socket = (options.socketFactory ?? nativeSocketFactory)(validatedWebSocketUrl(options.webSocketUrl));
    this.socket.addEventListener("message", this.handleMessage);
    this.socket.addEventListener("close", this.handleClose);
    this.socket.addEventListener("error", this.handleError);
    this.signal.addEventListener("abort", this.handleAbort, { once: true });
  }

  async start() {
    if (this.started) return;
    await this.waitForOpen();
    if (this.signal.aborted) throw new Error("The browser screencast was cancelled.");
    await this.command("Page.enable");
    await this.command("Page.startScreencast", {
      format: this.format,
      quality: this.format === "jpeg" ? this.quality : undefined,
      maxWidth: this.maxWidth,
      maxHeight: this.maxHeight,
      everyNthFrame: this.everyNthFrame,
    });
    this.started = true;
  }

  async nextFrame() {
    if (!this.started) await this.start();
    if (this.pendingFrame) {
      const frame = this.pendingFrame;
      this.pendingFrame = undefined;
      return frame;
    }
    if (this.closedError) throw this.closedError;
    return new Promise<BrowserCdpScreencastFrame>((resolve, reject) => {
      this.waiters.push({ resolve, reject });
    });
  }

  /**
   * Chromium does not guarantee that Page.startScreencast emits a frame for a
   * static page (notably a fresh about:blank target). Capture one frame over
   * the same CDP socket so a viewer can paint before the first DOM repaint.
   */
  async captureScreenshot(): Promise<BrowserCdpScreencastFrame> {
    if (!this.started) await this.start();
    const [screenshot, metrics] = await Promise.all([
      this.command("Page.captureScreenshot", {
        format: this.format,
        quality: this.format === "jpeg" ? this.quality : undefined,
        fromSurface: true,
      }),
      this.command("Page.getLayoutMetrics"),
    ]);
    const data = (screenshot as { data?: unknown } | undefined)?.data;
    if (typeof data !== "string") throw new Error("The browser CDP target returned an invalid screenshot.");
    const viewport = (metrics as {
      cssVisualViewport?: { clientWidth?: unknown; clientHeight?: unknown };
    } | undefined)?.cssVisualViewport;
    return {
      data: Uint8Array.from(Buffer.from(data, "base64")),
      mimeType: this.format === "jpeg" ? "image/jpeg" : "image/png",
      sessionId: 0,
      metadata: {
        deviceWidth: viewport?.clientWidth,
        deviceHeight: viewport?.clientHeight,
      },
      ack: () => undefined,
    };
  }

  close() {
    if (this.closedError) return;
    if (this.started && this.socket.readyState === SOCKET_OPEN) this.sendWithoutReply("Page.stopScreencast");
    this.fail(new Error("The browser screencast was closed."));
    this.socket.close(1000, "Fusion browser screencast closed");
  }

  private waitForOpen() {
    if (this.socket.readyState === SOCKET_OPEN) return Promise.resolve();
    return new Promise<void>((resolve, reject) => {
      const cleanup = () => {
        this.socket.removeEventListener("open", handleOpen);
        this.socket.removeEventListener("close", handleClose);
        this.socket.removeEventListener("error", handleError);
        this.signal.removeEventListener("abort", handleAbort);
      };
      const handleOpen = () => { cleanup(); resolve(); };
      const handleClose = () => { cleanup(); reject(new Error("The browser CDP target closed before connecting.")); };
      const handleError = () => { cleanup(); reject(new Error("The browser CDP target could not be reached.")); };
      const handleAbort = () => { cleanup(); reject(new Error("The browser screencast was cancelled.")); };
      this.socket.addEventListener("open", handleOpen);
      this.socket.addEventListener("close", handleClose);
      this.socket.addEventListener("error", handleError);
      this.signal.addEventListener("abort", handleAbort, { once: true });
    });
  }

  private command(method: string, params?: Record<string, unknown>) {
    if (this.socket.readyState !== SOCKET_OPEN) return Promise.reject(new Error("The browser CDP target is not open."));
    const id = this.nextCommandId++;
    return new Promise<unknown>((resolve, reject) => {
      this.commands.set(id, { resolve, reject });
      this.socket.send(JSON.stringify({ id, method, ...(params ? { params } : {}) }));
    });
  }

  private sendWithoutReply(method: string, params?: Record<string, unknown>) {
    if (this.socket.readyState !== SOCKET_OPEN) return;
    const id = this.nextCommandId++;
    this.socket.send(JSON.stringify({ id, method, ...(params ? { params } : {}) }));
  }

  private readonly handleMessage = (event: unknown) => {
    const raw = messageText(event);
    if (!raw) return;
    let message: CdpCommandResult;
    try {
      message = JSON.parse(raw) as CdpCommandResult;
    } catch {
      this.fail(new Error("The browser CDP target returned invalid JSON."));
      return;
    }
    if (typeof message.id === "number") {
      const command = this.commands.get(message.id);
      if (!command) return;
      this.commands.delete(message.id);
      if (message.error) command.reject(new Error(message.error.message || "The browser CDP command failed."));
      else command.resolve(message.result);
      return;
    }
    if (message.method !== "Page.screencastFrame") return;
    const params = message.params as { data?: unknown; sessionId?: unknown; metadata?: unknown } | undefined;
    if (typeof params?.data !== "string" || typeof params.sessionId !== "number") {
      this.fail(new Error("The browser CDP target returned an invalid frame."));
      return;
    }
    if (this.pendingFrame || this.waiters.length > 1) {
      this.fail(new Error("The browser CDP target exceeded the one-frame backpressure window."));
      return;
    }
    let acknowledged = false;
    const frame: BrowserCdpScreencastFrame = {
      data: Uint8Array.from(Buffer.from(params.data, "base64")),
      mimeType: this.format === "jpeg" ? "image/jpeg" : "image/png",
      sessionId: params.sessionId,
      metadata: params.metadata && typeof params.metadata === "object"
        ? params.metadata as Record<string, unknown>
        : {},
      ack: () => {
        if (acknowledged || this.closedError) return;
        acknowledged = true;
        this.sendWithoutReply("Page.screencastFrameAck", { sessionId: params.sessionId });
      },
    };
    const waiter = this.waiters.shift();
    if (waiter) waiter.resolve(frame);
    else this.pendingFrame = frame;
  };

  private readonly handleClose = () => this.fail(new Error("The browser CDP target closed."));
  private readonly handleError = () => this.fail(new Error("The browser CDP target failed."));
  private readonly handleAbort = () => {
    this.fail(new Error("The browser screencast was cancelled."));
    this.socket.close(1000, "Fusion browser screencast cancelled");
  };

  private fail(error: Error) {
    if (this.closedError) return;
    this.closedError = error;
    this.pendingFrame = undefined;
    for (const command of this.commands.values()) command.reject(error);
    this.commands.clear();
    for (const waiter of this.waiters.splice(0)) waiter.reject(error);
    this.signal.removeEventListener("abort", this.handleAbort);
    this.socket.removeEventListener("message", this.handleMessage);
    this.socket.removeEventListener("close", this.handleClose);
    this.socket.removeEventListener("error", this.handleError);
  }
}
