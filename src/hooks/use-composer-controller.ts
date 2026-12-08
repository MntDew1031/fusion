"use client";

import {
  useCallback,
  useRef,
  useState,
  type ChangeEventHandler,
  type Dispatch,
  type FormEventHandler,
  type KeyboardEventHandler,
  type SetStateAction,
} from "react";
import type { FusionChatController } from "@/hooks/use-fusion-chat-controller";
import {
  CHAT_ATTACHMENT_LIMITS,
  classifyChatAttachment,
  inferChatAttachmentMediaType,
  normalizeChatAttachmentName,
  readChatAttachmentDataUrl,
  type PendingComposerAttachment,
} from "@/lib/chat-attachment-types";

export interface StageComposerAttachmentsOptions {
  readonly readDataUrl?: (file: File, mediaType: string) => Promise<string>;
  readonly createId?: () => string;
}

export interface UseComposerControllerOptions {
  readonly submitMessage: FusionChatController["submitMessage"];
  readonly onBeforeSubmit?: () => void;
  readonly onSubmitted?: () => void;
  readonly onMetaEnter?: () => void;
  readonly onNotice: (message: string) => void;
}

export interface ComposerController {
  readonly input: string;
  readonly setInput: Dispatch<SetStateAction<string>>;
  readonly attachments: readonly PendingComposerAttachment[];
  readonly submit: FormEventHandler<HTMLFormElement>;
  readonly submitDraft: () => boolean;
  readonly onInputKeyDown: KeyboardEventHandler<HTMLTextAreaElement>;
  readonly stageAttachments: ChangeEventHandler<HTMLInputElement>;
  readonly removeAttachment: (id: string) => void;
  readonly resetDraft: () => void;
}

export async function stageComposerAttachments(
  existing: readonly PendingComposerAttachment[],
  selected: readonly File[],
  options: StageComposerAttachmentsOptions = {},
): Promise<PendingComposerAttachment[]> {
  if (existing.length + selected.length > CHAT_ATTACHMENT_LIMITS.maxFiles) {
    throw new Error(`Attach no more than ${CHAT_ATTACHMENT_LIMITS.maxFiles} files to one request.`);
  }

  const names = new Set(existing.flatMap((attachment) => attachment.part.filename
    ? [attachment.part.filename.toLocaleLowerCase("en-US")]
    : []));
  let totalBytes = existing.reduce((sum, attachment) => sum + attachment.bytes, 0);
  let imageCount = existing.filter((attachment) => attachment.kind === "image").length;
  const staged: PendingComposerAttachment[] = [];
  const readDataUrl = options.readDataUrl ?? readChatAttachmentDataUrl;
  const createId = options.createId ?? (() => globalThis.crypto.randomUUID());

  for (const file of selected) {
    const name = normalizeChatAttachmentName(file.webkitRelativePath || file.name);
    const mediaType = inferChatAttachmentMediaType(name, file.type);
    const kind = classifyChatAttachment(name, mediaType);
    if (!kind) throw new Error(`“${name}” is not a supported text, code, or image file.`);

    const normalizedName = name.toLocaleLowerCase("en-US");
    if (names.has(normalizedName)) throw new Error(`“${name}” is already attached.`);
    names.add(normalizedName);

    const maximumBytes = kind === "image"
      ? CHAT_ATTACHMENT_LIMITS.maxImageBytes
      : CHAT_ATTACHMENT_LIMITS.maxTextBytes;
    if (file.size > maximumBytes) {
      throw new Error(`“${name}” exceeds its ${Math.round(maximumBytes / 1_000)} KB limit.`);
    }

    totalBytes += file.size;
    if (totalBytes > CHAT_ATTACHMENT_LIMITS.maxTotalBytes) {
      throw new Error("Attachments exceed Fusion’s 1.25 MB context budget.");
    }
    if (kind === "image" && ++imageCount > CHAT_ATTACHMENT_LIMITS.maxImages) {
      throw new Error(`Attach no more than ${CHAT_ATTACHMENT_LIMITS.maxImages} images at once.`);
    }

    staged.push({
      id: createId(),
      bytes: file.size,
      kind,
      part: {
        type: "file",
        filename: name,
        mediaType,
        url: await readDataUrl(file, mediaType),
      },
    });
  }

  return staged;
}

/**
 * Owns only the unsent composer draft. Conversation hydration, streaming,
 * approvals, provider transport, and durable thread state stay in the shared
 * Fusion chat controller.
 */
export function useComposerController({
  submitMessage,
  onBeforeSubmit,
  onSubmitted,
  onMetaEnter,
  onNotice,
}: UseComposerControllerOptions): ComposerController {
  const [input, setInput] = useState("");
  const [attachments, setAttachments] = useState<PendingComposerAttachment[]>([]);
  const attachmentsRef = useRef<readonly PendingComposerAttachment[]>([]);
  const stagingQueueRef = useRef<Promise<void>>(Promise.resolve());
  const draftRevisionRef = useRef(0);

  const replaceAttachments = useCallback((next: readonly PendingComposerAttachment[]) => {
    attachmentsRef.current = next;
    setAttachments([...next]);
  }, []);

  const resetDraft = useCallback(() => {
    draftRevisionRef.current += 1;
    setInput("");
    replaceAttachments([]);
  }, [replaceAttachments]);

  const removeAttachment = useCallback((id: string) => {
    replaceAttachments(attachmentsRef.current.filter((attachment) => attachment.id !== id));
  }, [replaceAttachments]);

  const stageAttachments = useCallback<ChangeEventHandler<HTMLInputElement>>((event) => {
    const selected = Array.from(event.currentTarget.files ?? []);
    event.currentTarget.value = "";
    if (selected.length === 0) return;

    const draftRevision = draftRevisionRef.current;
    const queued = stagingQueueRef.current.then(async () => {
      const staged = await stageComposerAttachments(attachmentsRef.current, selected);
      if (draftRevision !== draftRevisionRef.current) return;
      replaceAttachments([...attachmentsRef.current, ...staged]);
    });
    stagingQueueRef.current = queued.catch(() => undefined);
    void queued.catch((error: unknown) => {
      onNotice(error instanceof Error ? error.message : "The selected attachment could not be added.");
    });
  }, [onNotice, replaceAttachments]);

  const submitDraft = useCallback(() => {
    const text = input.trim();
    if (!text && attachmentsRef.current.length === 0) return false;
    onBeforeSubmit?.();
    const submitted = submitMessage({
      text: text || undefined,
      files: attachmentsRef.current.map((attachment) => attachment.part),
    });
    if (!submitted) return false;
    onSubmitted?.();
    resetDraft();
    return true;
  }, [input, onBeforeSubmit, onSubmitted, resetDraft, submitMessage]);

  const submit = useCallback<FormEventHandler<HTMLFormElement>>((event) => {
    event.preventDefault();
    submitDraft();
  }, [submitDraft]);

  const onInputKeyDown = useCallback<KeyboardEventHandler<HTMLTextAreaElement>>((event) => {
    if (event.nativeEvent.isComposing) return;
    if ((event.metaKey || event.ctrlKey) && event.key === "Enter") {
      event.preventDefault();
      onMetaEnter?.();
      return;
    }
    if (event.key === "Enter" && !event.shiftKey) {
      event.preventDefault();
      submitDraft();
    }
  }, [onMetaEnter, submitDraft]);

  return {
    input,
    setInput,
    attachments,
    submit,
    submitDraft,
    onInputKeyDown,
    stageAttachments,
    removeAttachment,
    resetDraft,
  };
}
