"use client";

import { FileImage, FileText, X } from "lucide-react";
import { formatAttachmentBytes } from "@/lib/chat-attachment-types";

export interface ChatAttachmentCardProps {
  readonly name: string;
  readonly mediaType: string;
  readonly bytes: number;
  readonly url?: string;
  readonly onRemove?: () => void;
}

export function ChatAttachmentCard({
  name,
  mediaType,
  bytes,
  url,
  onRemove,
}: ChatAttachmentCardProps) {
  const image = mediaType.startsWith("image/");

  return (
    <div className={`chat-attachment-card ${image ? "image" : "text"}`}>
      {image && url ? (
        <span
          className="chat-attachment-preview"
          role="img"
          aria-label={`${name} preview`}
          style={{ backgroundImage: `url(${JSON.stringify(url)})` }}
        />
      ) : image ? <FileImage size={15} /> : <FileText size={15} />}
      <span>
        <strong>{name}</strong>
        <small>{formatAttachmentBytes(bytes)} · {image ? "image" : "context file"}</small>
      </span>
      {onRemove && (
        <button type="button" onClick={onRemove} aria-label={`Remove ${name}`} title={`Remove ${name}`}>
          <X size={13} />
        </button>
      )}
    </div>
  );
}
