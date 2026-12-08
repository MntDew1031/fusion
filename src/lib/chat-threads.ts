import { isTextUIPart, type UIMessage } from "ai";

export type ChatServerPresentation = {
  serverId: string | null;
  serverLabel: string | null;
  serverDisconnected: boolean;
  serverNotices: { id: string; label: string }[];
};

export type PersistedThreadSummary = Partial<ChatServerPresentation> & {
  id: string;
  title: string;
  updatedAt: number;
  pinned?: boolean;
  archived?: boolean;
};

export type ChatThreadPresentation = {
  pinned: boolean;
  archived: boolean;
  renamed: boolean;
};

const PRESENTATION_METADATA_KEY = "fusionPresentation";

export function threadBelongsToResource(
  thread: { resourceId: string } | null | undefined,
  resourceId: string,
) {
  return !thread || thread.resourceId === resourceId;
}

export function threadCanBeDeletedByResource(
  thread: { resourceId: string } | null | undefined,
  resourceId: string,
) {
  return Boolean(thread && thread.resourceId === resourceId);
}

const FALLBACK_TITLES = new Set([
  "Fusion session",
  "New Thread",
  "Subscription coding session",
  "Untitled session",
]);

export function shortThreadTitle(value: string) {
  const normalized = value.replace(/\s+/g, " ").trim();
  if (!normalized) return "Fusion session";
  return normalized.length > 46 ? `${normalized.slice(0, 43)}…` : normalized;
}

export function titleForPersistedThread(messages: UIMessage[], storedTitle?: string, preferStored = false) {
  if (preferStored && storedTitle?.trim()) return shortThreadTitle(storedTitle);
  const firstUserMessage = messages.find((message) => message.role === "user");
  const firstUserText = firstUserMessage?.parts
    .filter(isTextUIPart)
    .map((part) => part.text)
    .join(" ")
    .trim();
  if (firstUserText) return shortThreadTitle(firstUserText);
  if (storedTitle && !FALLBACK_TITLES.has(storedTitle)) return shortThreadTitle(storedTitle);
  return "Fusion session";
}

export function chatThreadPresentation(metadata?: Record<string, unknown>): ChatThreadPresentation {
  const raw = metadata?.[PRESENTATION_METADATA_KEY];
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return { pinned: false, archived: false, renamed: false };
  }
  const record = raw as Record<string, unknown>;
  return {
    pinned: record.pinned === true,
    archived: record.archived === true,
    renamed: record.renamed === true,
  };
}

export function withChatThreadPresentation(
  metadata: Record<string, unknown> | undefined,
  patch: Partial<ChatThreadPresentation>,
) {
  const current = chatThreadPresentation(metadata);
  return {
    ...metadata,
    [PRESENTATION_METADATA_KEY]: {
      ...current,
      ...patch,
    },
  };
}
