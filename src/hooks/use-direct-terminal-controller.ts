"use client";

import {
  useEffect,
  useRef,
  useState,
  type FormEvent,
  type KeyboardEvent as ReactKeyboardEvent,
  type PointerEvent as ReactPointerEvent,
} from "react";
import type {
  TerminalConnectionState,
  TerminalEntry,
  TerminalTab,
} from "@/components/workspace/primary-terminal-panel";
import { useStableEvent } from "@/hooks/use-stable-event";
import {
  directTerminalDimensions,
  nextDirectTerminalHistoryIndex,
  resolveDirectTerminalExecution,
} from "@/lib/direct-terminal-controller";

type TerminalSocketMessage =
  | { type: "ready"; sessionId: string; reconnecting: boolean; running: boolean }
  | { type: "started"; sessionId: string; command: string; cwd: string }
  | { type: "output"; stream: "stdout" | "stderr"; data: string; sequence: number }
  | { type: "exit"; exitCode: number; signal: number | null }
  | { type: "truncated"; maxBytes: number }
  | { type: "error"; message: string }
  | { type: "pong" };

interface DirectTerminalControllerOptions {
  open: boolean;
  hydrated: boolean;
  connectionId: string;
  workspaceRoot: string;
  workspaceMode: "browser" | "server";
  storageKey: (key: string) => string;
  onCommandComplete: () => void;
}

const initialTerminalTab = (): TerminalTab => ({
  id: "terminal-1",
  label: "shell 1",
  cwd: ".",
  entries: [],
});

export function useDirectTerminalController({
  open,
  hydrated,
  connectionId,
  workspaceRoot,
  workspaceMode,
  storageKey,
  onCommandComplete,
}: DirectTerminalControllerOptions) {
  const [command, setCommand] = useState("");
  const [cwd, setCwd] = useState(".");
  const [entries, setEntries] = useState<TerminalEntry[]>([]);
  const [tabs, setTabs] = useState<TerminalTab[]>(() => [initialTerminalTab()]);
  const [activeTabId, setActiveTabId] = useState("terminal-1");
  const [history, setHistory] = useState<string[]>([]);
  const [historyOpen, setHistoryOpen] = useState(false);
  const [running, setRunning] = useState(false);
  const [connectionState, setConnectionState] = useState<TerminalConnectionState>("idle");
  const [connectionError, setConnectionError] = useState<string | null>(null);
  const [height, setHeight] = useState(250);
  const [expanded, setExpanded] = useState(false);

  const outputRef = useRef<HTMLDivElement>(null);
  const socketRef = useRef<WebSocket | null>(null);
  const openRef = useRef(false);
  const runningRef = useRef(false);
  const sessionIdRef = useRef<string | null>(null);
  const cursorRef = useRef(0);
  const activeEntryRef = useRef<string | null>(null);
  const pendingCwdRef = useRef<string | null>(null);
  const reconnectTimerRef = useRef<number | null>(null);
  const reconnectAttemptsRef = useRef(0);
  const historyIndexRef = useRef(-1);
  const historyHydratingRef = useRef(false);
  const recordCompletion = useStableEvent(onCommandComplete);

  const dimensions = useStableEvent(() => {
    const width = outputRef.current?.clientWidth ?? 800;
    const panelHeight = outputRef.current?.clientHeight ?? 240;
    return directTerminalDimensions(width, panelHeight);
  });

  const resetTransport = useStableEvent(() => {
    if (reconnectTimerRef.current) window.clearTimeout(reconnectTimerRef.current);
    reconnectTimerRef.current = null;
    reconnectAttemptsRef.current = 0;
    sessionIdRef.current = null;
    cursorRef.current = 0;
    activeEntryRef.current = null;
    pendingCwdRef.current = null;
    if (socketRef.current?.readyState === WebSocket.OPEN) {
      socketRef.current.send(JSON.stringify({ type: "close" }));
    }
    socketRef.current?.close();
    socketRef.current = null;
    setRunning(false);
    setConnectionState("idle");
    setConnectionError(null);
  });

  const updateActiveSnapshot = useStableEvent((nextTabs: TerminalTab[]) => nextTabs.map((tab) => tab.id === activeTabId
    ? { ...tab, cwd, entries }
    : tab));

  const applySocketMessage = useStableEvent((message: TerminalSocketMessage) => {
    if (message.type === "ready") {
      sessionIdRef.current = message.sessionId;
      reconnectAttemptsRef.current = 0;
      setConnectionState("connected");
      setConnectionError(null);
      setRunning(message.running);
      return;
    }
    if (message.type === "output") {
      cursorRef.current = Math.max(cursorRef.current, message.sequence);
      const entryId = activeEntryRef.current;
      if (!entryId) return;
      setEntries((current) => current.map((entry) => entry.id === entryId ? {
        ...entry,
        [message.stream]: `${entry[message.stream]}${message.data}`,
      } : entry));
      return;
    }
    if (message.type === "exit") {
      const entryId = activeEntryRef.current;
      if (entryId) {
        setEntries((current) => current.map((entry) => entry.id === entryId
          ? { ...entry, exitCode: message.exitCode, running: false }
          : entry));
      }
      activeEntryRef.current = null;
      if (message.exitCode === 0 && pendingCwdRef.current) setCwd(pendingCwdRef.current);
      pendingCwdRef.current = null;
      setRunning(false);
      recordCompletion();
      return;
    }
    if (message.type === "truncated") {
      const entryId = activeEntryRef.current;
      if (entryId) {
        setEntries((current) => current.map((entry) => entry.id === entryId ? {
          ...entry,
          stderr: `${entry.stderr}\nOutput stopped after ${Math.round(message.maxBytes / 1024)} KB.`.trim(),
        } : entry));
      }
      return;
    }
    if (message.type === "error") {
      const entryId = activeEntryRef.current;
      if (entryId) {
        setEntries((current) => current.map((entry) => entry.id === entryId ? {
          ...entry,
          exitCode: 1,
          stderr: `${entry.stderr}\n${message.message}`.trim(),
          running: false,
        } : entry));
      }
      activeEntryRef.current = null;
      pendingCwdRef.current = null;
      setRunning(false);
      setConnectionError(message.message);
    }
  });

  const connect = async function connectTerminal(reconnecting = false): Promise<WebSocket> {
    if (socketRef.current?.readyState === WebSocket.OPEN) return socketRef.current;
    setConnectionState(reconnecting ? "reconnecting" : "connecting");
    setConnectionError(null);
    const response = await fetch("/api/terminal/session", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ connectionId, workspaceRoot }),
    });
    const payload = await response.json() as { ticket?: string; path?: string; endpoint?: string; error?: string };
    if (!response.ok || !payload.ticket || !payload.path) {
      throw new Error(payload.error ?? "The terminal stream could not be authorized.");
    }
    const scheme = window.location.protocol === "https:" ? "wss:" : "ws:";
    const url = new URL(payload.endpoint ?? payload.path, `${scheme}//${window.location.host}`);
    url.searchParams.set("ticket", payload.ticket);
    if (sessionIdRef.current) {
      url.searchParams.set("sessionId", sessionIdRef.current);
      url.searchParams.set("cursor", String(cursorRef.current));
    }
    return new Promise<WebSocket>((resolve, reject) => {
      const socket = new WebSocket(url);
      const timer = window.setTimeout(() => {
        socket.close();
        reject(new Error("The terminal stream timed out."));
      }, 8_000);
      socket.addEventListener("open", () => {
        window.clearTimeout(timer);
        socketRef.current = socket;
        resolve(socket);
      }, { once: true });
      socket.addEventListener("message", (event) => {
        try {
          applySocketMessage(JSON.parse(String(event.data)) as TerminalSocketMessage);
        } catch {
          setConnectionError("Fusion received an invalid terminal event.");
        }
      });
      socket.addEventListener("error", () => {
        window.clearTimeout(timer);
        reject(new Error("The terminal stream could not connect."));
      }, { once: true });
      socket.addEventListener("close", () => {
        if (socketRef.current !== socket) return;
        socketRef.current = null;
        if (!openRef.current || !runningRef.current || reconnectAttemptsRef.current >= 3) {
          if (runningRef.current) setConnectionState("error");
          return;
        }
        reconnectAttemptsRef.current += 1;
        setConnectionState("reconnecting");
        reconnectTimerRef.current = window.setTimeout(() => {
          void connectTerminal(true).catch((error) => {
            setConnectionState("error");
            setConnectionError(error instanceof Error ? error.message : "The terminal stream could not reconnect.");
          });
        }, Math.min(4_000, 600 * reconnectAttemptsRef.current));
      });
    });
  };

  const execute = useStableEvent(async (rawCommand: string) => {
    const nextCommand = rawCommand.trim();
    if (!nextCommand || running || workspaceMode !== "server") return;
    setCommand("");
    historyIndexRef.current = -1;
    setHistory((current) => [nextCommand, ...current.filter((entry) => entry !== nextCommand)].slice(0, 100));
    setRunning(true);
    const id = globalThis.crypto?.randomUUID?.() ?? `terminal-${Date.now()}`;
    setEntries((current) => [...current, {
      id,
      command: nextCommand,
      cwd,
      exitCode: null,
      stdout: "",
      stderr: "",
      running: true,
    }].slice(-40));

    try {
      const execution = resolveDirectTerminalExecution(nextCommand, cwd);

      const socket = await connect();
      pendingCwdRef.current = execution.changesDirectory ? execution.requestedCwd : null;
      activeEntryRef.current = id;
      cursorRef.current = 0;
      socket.send(JSON.stringify({
        type: "run",
        command: execution.command,
        cwd: execution.requestedCwd,
        ...dimensions(),
      }));
    } catch (error) {
      const message = error instanceof Error ? error.message : "The terminal stream could not connect.";
      setEntries((current) => current.map((entry) => entry.id === id ? {
        ...entry,
        exitCode: 1,
        stderr: message,
        running: false,
      } : entry));
      setRunning(false);
      setConnectionState("error");
      setConnectionError(message);
    }
  });

  const addTab = useStableEvent(() => {
    if (running) return;
    resetTransport();
    const id = globalThis.crypto?.randomUUID?.() ?? `terminal-${Date.now()}`;
    const nextIndex = tabs.length + 1;
    setTabs((current) => [...updateActiveSnapshot(current), {
      id,
      label: `shell ${nextIndex}`,
      cwd: ".",
      entries: [],
    }]);
    setActiveTabId(id);
    setCwd(".");
    setEntries([]);
    setCommand("");
    historyIndexRef.current = -1;
  });

  const selectTab = useStableEvent((id: string) => {
    if (id === activeTabId || running) return;
    const target = tabs.find((tab) => tab.id === id);
    if (!target) return;
    resetTransport();
    setTabs((current) => updateActiveSnapshot(current));
    setActiveTabId(id);
    setCwd(target.cwd);
    setEntries(target.entries);
    setCommand("");
    historyIndexRef.current = -1;
  });

  const closeTab = useStableEvent((id: string) => {
    if (running || tabs.length === 1) return;
    const snapshots = updateActiveSnapshot(tabs);
    const index = snapshots.findIndex((tab) => tab.id === id);
    if (index < 0) return;
    const remaining = snapshots.filter((tab) => tab.id !== id);
    if (id === activeTabId) {
      resetTransport();
      const next = remaining[Math.min(index, remaining.length - 1)];
      setActiveTabId(next.id);
      setCwd(next.cwd);
      setEntries(next.entries);
      setCommand("");
    }
    setTabs(remaining);
    historyIndexRef.current = -1;
  });

  const navigateHistory = useStableEvent((event: ReactKeyboardEvent<HTMLInputElement>) => {
    if (event.key !== "ArrowUp" && event.key !== "ArrowDown") return;
    if (history.length === 0) return;
    event.preventDefault();
    const nextIndex = nextDirectTerminalHistoryIndex(event.key, historyIndexRef.current, history.length);
    historyIndexRef.current = nextIndex;
    setCommand(nextIndex < 0 ? "" : history[nextIndex]);
  });

  const startResize = useStableEvent((event: ReactPointerEvent<HTMLButtonElement>) => {
    if (window.matchMedia("(max-width: 1040px)").matches) return;
    event.preventDefault();
    const panel = event.currentTarget.parentElement;
    const editorColumn = panel?.parentElement;
    if (!panel || !editorColumn) return;
    const startY = event.clientY;
    const startHeight = panel.getBoundingClientRect().height;
    const maximum = Math.max(250, editorColumn.getBoundingClientRect().height - 170);
    const onMove = (moveEvent: PointerEvent) => {
      const next = Math.min(maximum, Math.max(150, startHeight + startY - moveEvent.clientY));
      setHeight(Math.round(next));
      setExpanded(next > 340);
    };
    const onUp = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", onUp);
      document.body.classList.remove("terminal-resizing");
    };
    document.body.classList.add("terminal-resizing");
    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", onUp, { once: true });
  });

  const resizeWithKeyboard = useStableEvent((event: ReactKeyboardEvent<HTMLButtonElement>) => {
    if (event.key !== "ArrowUp" && event.key !== "ArrowDown") return;
    event.preventDefault();
    setHeight((current) => Math.min(640, Math.max(150, current + (event.key === "ArrowUp" ? 32 : -32))));
  });

  const toggleExpansion = useStableEvent(() => {
    const nextExpanded = !expanded;
    setExpanded(nextExpanded);
    setHeight(nextExpanded ? Math.min(640, Math.round(window.innerHeight * 0.58)) : 250);
  });

  const reconnect = useStableEvent(() => {
    void connect(Boolean(sessionIdRef.current)).catch((error) => {
      setConnectionState("error");
      setConnectionError(error instanceof Error ? error.message : "The terminal stream could not reconnect.");
    });
  });

  const chooseHistory = useStableEvent((historyCommand: string, index: number) => {
    setCommand(historyCommand);
    historyIndexRef.current = index;
    setHistoryOpen(false);
  });

  const changeCommand = useStableEvent((nextCommand: string) => {
    setCommand(nextCommand);
    historyIndexRef.current = -1;
  });

  const interrupt = useStableEvent(() => {
    if (socketRef.current?.readyState !== WebSocket.OPEN || !running) return;
    socketRef.current.send(JSON.stringify({ type: "interrupt" }));
  });

  const submit = useStableEvent((event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    void execute(command);
  });

  const resetWorkspace = useStableEvent(() => {
    resetTransport();
    const initial = initialTerminalTab();
    setTabs([initial]);
    setActiveTabId(initial.id);
    setCwd(".");
    setEntries([]);
    setCommand("");
    historyIndexRef.current = -1;
  });

  useEffect(() => {
    if (!hydrated) return;
    const key = storageKey(`fusion-terminal-history:${connectionId}:${workspaceRoot}`);
    historyHydratingRef.current = true;
    let cancelled = false;
    let nextHistory: string[] = [];
    try {
      const parsed = JSON.parse(window.localStorage.getItem(key) ?? "[]") as unknown;
      nextHistory = Array.isArray(parsed)
        ? parsed.filter((entry): entry is string => typeof entry === "string").slice(0, 100)
        : [];
    } catch {
      window.localStorage.removeItem(key);
    }
    queueMicrotask(() => {
      if (cancelled) return;
      setHistory(nextHistory);
      historyIndexRef.current = -1;
    });
    return () => { cancelled = true; };
  }, [connectionId, hydrated, storageKey, workspaceRoot]);

  useEffect(() => {
    if (!hydrated) return;
    if (historyHydratingRef.current) {
      historyHydratingRef.current = false;
      return;
    }
    window.localStorage.setItem(
      storageKey(`fusion-terminal-history:${connectionId}:${workspaceRoot}`),
      JSON.stringify(history.slice(0, 100)),
    );
  }, [connectionId, history, hydrated, storageKey, workspaceRoot]);

  useEffect(() => {
    openRef.current = open;
    runningRef.current = running;
  }, [open, running]);

  useEffect(() => {
    if (!open) return;
    const frame = window.requestAnimationFrame(() => {
      const output = outputRef.current;
      if (output) output.scrollTop = output.scrollHeight;
    });
    return () => window.cancelAnimationFrame(frame);
  }, [entries, open, running]);

  useEffect(() => {
    if (open) return;
    const task = window.setTimeout(() => resetTransport(), 0);
    return () => window.clearTimeout(task);
  }, [open, resetTransport]);

  useEffect(() => () => {
    if (reconnectTimerRef.current) window.clearTimeout(reconnectTimerRef.current);
    socketRef.current?.close();
  }, []);

  useEffect(() => {
    if (!running || socketRef.current?.readyState !== WebSocket.OPEN) return;
    socketRef.current.send(JSON.stringify({ type: "resize", ...dimensions() }));
  }, [dimensions, height, running]);

  return {
    height,
    expanded,
    tabs,
    activeTabId,
    running,
    connectionState,
    connectionError,
    historyOpen,
    history,
    entries,
    command,
    cwd,
    outputRef,
    startResize,
    resizeWithKeyboard,
    toggleExpansion,
    selectTab,
    closeTab,
    addTab,
    toggleHistory: () => setHistoryOpen((current) => !current),
    clearOutput: () => setEntries([]),
    reconnect,
    clearHistory: () => setHistory([]),
    chooseHistory,
    changeCommand,
    navigateHistory,
    interrupt,
    submit,
    execute,
    resetTransport,
    resetWorkspace,
  };
}
