import type { EditorFile, EditorSnapshot } from "@/lib/editor-types";
import { DEFAULT_WORKSPACE_FILES } from "@/components/workspace/ide-workspace-defaults";

class ClientChatContext {
  files: EditorFile[] = DEFAULT_WORKSPACE_FILES;
  activePath = DEFAULT_WORKSPACE_FILES[0].path;
  threadId = "fusion-local-thread";
  selection: EditorSnapshot["selection"] = null;

  update(next: Partial<Pick<ClientChatContext, "files" | "activePath" | "threadId" | "selection">>) {
    if (next.files !== undefined) this.files = next.files;
    if (next.activePath !== undefined) this.activePath = next.activePath;
    if (next.threadId !== undefined) this.threadId = next.threadId;
    if (next.selection !== undefined) this.selection = next.selection;
  }

  snapshot(): EditorSnapshot {
    return {
      activePath: this.activePath,
      selection: this.selection,
      files: this.files,
    };
  }
}

const clientChatContext = new ClientChatContext();

export const getClientChatSnapshot = () => clientChatContext.snapshot();
export const getClientChatSelection = () => clientChatContext.selection;
export const updateClientChatContext = (
  next: Partial<Pick<ClientChatContext, "files" | "activePath" | "threadId" | "selection">>,
) => clientChatContext.update(next);
export const synchronizeClientFiles = (files: EditorFile[]) => clientChatContext.update({ files });
export const synchronizeClientActivePath = (path: string) => clientChatContext.update({ activePath: path });
export const synchronizeClientThreadId = (threadId: string) => clientChatContext.update({ threadId });
export const synchronizeClientSelection = (selection: EditorSnapshot["selection"]) => clientChatContext.update({ selection });
export const synchronizeClientWorkspace = (
  files: EditorFile[],
  activePath: string,
  selection: EditorSnapshot["selection"],
) => clientChatContext.update({ files, activePath, selection });
