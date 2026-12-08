import type { Metadata } from "next";
import Link from "next/link";
import { notFound } from "next/navigation";
import { Clock3, LockKeyhole } from "lucide-react";
import { FusionWordmark } from "@/components/fusion-wordmark";
import { parseChatContent } from "@/lib/chat-content";
import { readSharedConversation } from "@/lib/conversation-shares";

export const dynamic = "force-dynamic";

export const metadata: Metadata = {
  title: "Shared conversation — Fusion",
  description: "A read-only Fusion conversation snapshot.",
  robots: { index: false, follow: false, nocache: true },
  referrer: "no-referrer",
};

export default async function SharedConversationPage({
  params,
}: {
  params: Promise<{ token: string }>;
}) {
  const { token } = await params;
  let share: Awaited<ReturnType<typeof readSharedConversation>>;
  try {
    share = await readSharedConversation(token);
  } catch {
    notFound();
  }

  return (
    <main className="shared-conversation-shell">
      <header className="shared-conversation-header">
        <Link href="/" className="shared-conversation-brand" aria-label="Open Fusion workspace">
          <FusionWordmark />
        </Link>
        <span><LockKeyhole size={14} /> Read-only snapshot</span>
      </header>
      <article className="shared-conversation-document" aria-labelledby="shared-conversation-title">
        <div className="shared-conversation-intro">
          <span className="settings-kicker">Shared conversation</span>
          <h1 id="shared-conversation-title">{share.title}</h1>
          <p>This snapshot excludes tool payloads, attachment contents, workspace files, and provider credentials.</p>
          <div><Clock3 size={14} /> Link expires {new Date(share.expiresAt).toLocaleString()}</div>
        </div>
        <div className="shared-conversation-messages">
          {share.conversation.messages.map((message) => (
            <section key={message.id} className={`shared-conversation-message ${message.role}`}>
              <header>{message.role === "user" ? "You" : message.role === "assistant" ? "Fusion" : "System"}</header>
              <div>
                {message.text ? parseChatContent(message.text).map((segment, index) => segment.kind === "code" ? (
                  <figure key={`${message.id}-code-${index}`} className="shared-code-card">
                    <figcaption>{segment.language}</figcaption>
                    <pre><code>{segment.content}</code></pre>
                  </figure>
                ) : <p key={`${message.id}-text-${index}`}>{segment.content}</p>) : (
                  <p className="shared-conversation-omitted">Tool activity omitted from this snapshot.</p>
                )}
                {message.text && message.omittedToolActivity > 0 && (
                  <p className="shared-conversation-omitted">
                    {message.omittedToolActivity} tool {message.omittedToolActivity === 1 ? "activity" : "activities"} omitted from this snapshot.
                  </p>
                )}
                {message.attachments.length > 0 && (
                  <ul aria-label="Attachment metadata">
                    {message.attachments.map((attachment) => <li key={`${message.id}-${attachment.name}`}>{attachment.name} · {attachment.mediaType}</li>)}
                  </ul>
                )}
              </div>
            </section>
          ))}
        </div>
      </article>
    </main>
  );
}
