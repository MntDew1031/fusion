import { AgentBrowser } from "@/components/agent-browser";
import { webCodeWorkspaceEnabled } from "@/lib/web-code-workspace";

export const dynamic = "force-dynamic";

export default async function BrowserPopoutPage({
  searchParams,
}: {
  searchParams: Promise<{ threadId?: string; workspaceKey?: string }>;
}) {
  const query = await searchParams;
  return (
    <main className="browser-popout-page">
      <AgentBrowser
        popout
        codeWorkspaceEnabled={webCodeWorkspaceEnabled()}
        threadId={query.threadId?.trim() || "fusion-local-thread"}
        workspaceKey={query.workspaceKey?.trim() || "browser-browser"}
      />
    </main>
  );
}
