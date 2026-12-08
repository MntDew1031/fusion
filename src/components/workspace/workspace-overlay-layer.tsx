"use client";

import type {
  ChangeEventHandler,
  ComponentPropsWithoutRef,
  ComponentRef,
  ElementType,
  Ref,
  RefObject,
} from "react";
import { ArtifactCitationInspector } from "@/components/artifact-citation-inspector";
import { GitRemoteSettings } from "@/components/git-remote-settings";
import { CHAT_ATTACHMENT_ACCEPT } from "@/lib/chat-attachment-types";
import { WorkspaceCodeReviewDialogHost } from "@/components/workspace/workspace-code-review-dialog-host";
import { WorkspaceConversationDialogHost } from "@/components/workspace/workspace-conversation-dialog-host";
import { WorkspaceDeckHost } from "@/components/workspace/workspace-deck-host";
import { WorkspaceFileDialogHost } from "@/components/workspace/workspace-file-dialog-host";
import { WorkspaceGitPushDialogHost } from "@/components/workspace/workspace-git-push-dialog-host";
import { WorkspaceSettingsDeckHost } from "@/components/workspace/workspace-settings-deck-host";
import { WorkspaceSourceControlDialogHost } from "@/components/workspace/workspace-source-control-dialog-host";
import { WorkspaceUploadDialogHost } from "@/components/workspace/workspace-upload-dialog-host";
import { WorkspaceUtilityDeckHost } from "@/components/workspace/workspace-utility-deck-host";

type PropsOf<T extends ElementType> = ComponentPropsWithoutRef<T>;
type RefOf<T extends ElementType> = Ref<ComponentRef<T>>;

interface WorkspaceOverlayRefs {
  readonly deck: RefOf<typeof WorkspaceDeckHost>;
  readonly utilityDeck: RefOf<typeof WorkspaceUtilityDeckHost>;
  readonly settingsDeck: RefOf<typeof WorkspaceSettingsDeckHost>;
  readonly conversationDialog: RefOf<typeof WorkspaceConversationDialogHost>;
  readonly gitPushDialog: RefOf<typeof WorkspaceGitPushDialogHost>;
  readonly sourceControlDialog: RefOf<typeof WorkspaceSourceControlDialogHost>;
  readonly uploadDialog: RefOf<typeof WorkspaceUploadDialogHost>;
  readonly fileDialog: RefOf<typeof WorkspaceFileDialogHost>;
  readonly codeReviewDialog: RefOf<typeof WorkspaceCodeReviewDialogHost>;
}

interface WorkspaceOverlayInputBindings {
  readonly importInput: Ref<HTMLInputElement>;
  readonly uploadFilesInput: Ref<HTMLInputElement>;
  readonly uploadFolderInput: RefObject<HTMLInputElement | null>;
  readonly chatFilesInput: Ref<HTMLInputElement>;
  readonly chatFolderInput: RefObject<HTMLInputElement | null>;
  readonly onImport: ChangeEventHandler<HTMLInputElement>;
  readonly onUpload: ChangeEventHandler<HTMLInputElement>;
  readonly onChatAttachment: ChangeEventHandler<HTMLInputElement>;
}

export interface WorkspaceOverlayLayerProps {
  readonly refs: WorkspaceOverlayRefs;
  readonly deck: PropsOf<typeof WorkspaceDeckHost>;
  readonly utilityDeck: PropsOf<typeof WorkspaceUtilityDeckHost>;
  readonly conversationDialog: PropsOf<typeof WorkspaceConversationDialogHost>;
  readonly settingsDeck: PropsOf<typeof WorkspaceSettingsDeckHost>;
  readonly artifactCitation: PropsOf<typeof ArtifactCitationInspector> | null;
  readonly gitRemoteSettings: PropsOf<typeof GitRemoteSettings> | null;
  readonly gitPushDialog: PropsOf<typeof WorkspaceGitPushDialogHost>;
  readonly sourceControlDialog: PropsOf<typeof WorkspaceSourceControlDialogHost>;
  readonly uploadDialog: PropsOf<typeof WorkspaceUploadDialogHost>;
  readonly fileDialog: PropsOf<typeof WorkspaceFileDialogHost>;
  readonly codeReviewDialog: PropsOf<typeof WorkspaceCodeReviewDialogHost>;
  readonly inputs: WorkspaceOverlayInputBindings;
  readonly notice: string | null;
}

function assignDirectoryInput(
  target: RefObject<HTMLInputElement | null>,
  element: HTMLInputElement | null,
) {
  target.current = element;
  element?.setAttribute("webkitdirectory", "");
}

/** Keeps infrequent decks, dialogs, hidden inputs, and notices out of the workbench coordinator JSX. */
export function WorkspaceOverlayLayer({
  refs: {
    deck: deckRef,
    utilityDeck: utilityDeckRef,
    settingsDeck: settingsDeckRef,
    conversationDialog: conversationDialogRef,
    gitPushDialog: gitPushDialogRef,
    sourceControlDialog: sourceControlDialogRef,
    uploadDialog: uploadDialogRef,
    fileDialog: fileDialogRef,
    codeReviewDialog: codeReviewDialogRef,
  },
  deck,
  utilityDeck,
  conversationDialog,
  settingsDeck,
  artifactCitation,
  gitRemoteSettings,
  gitPushDialog,
  sourceControlDialog,
  uploadDialog,
  fileDialog,
  codeReviewDialog,
  inputs: {
    importInput: importInputRef,
    uploadFilesInput: uploadFilesInputRef,
    uploadFolderInput: uploadFolderInputRef,
    chatFilesInput: chatFilesInputRef,
    chatFolderInput: chatFolderInputRef,
    onImport,
    onUpload,
    onChatAttachment,
  },
  notice,
}: WorkspaceOverlayLayerProps) {
  return (
    <>
      <WorkspaceDeckHost ref={deckRef} {...deck} />
      <WorkspaceUtilityDeckHost ref={utilityDeckRef} {...utilityDeck} />
      <WorkspaceConversationDialogHost ref={conversationDialogRef} {...conversationDialog} />
      <WorkspaceSettingsDeckHost ref={settingsDeckRef} {...settingsDeck} />
      {artifactCitation && (
        <ArtifactCitationInspector
          key={`${artifactCitation.citation.reference}:${artifactCitation.citation.target}`}
          {...artifactCitation}
        />
      )}
      {gitRemoteSettings && <GitRemoteSettings {...gitRemoteSettings} />}
      <WorkspaceGitPushDialogHost ref={gitPushDialogRef} {...gitPushDialog} />
      <WorkspaceSourceControlDialogHost ref={sourceControlDialogRef} {...sourceControlDialog} />
      <WorkspaceUploadDialogHost ref={uploadDialogRef} {...uploadDialog} />
      <WorkspaceFileDialogHost ref={fileDialogRef} {...fileDialog} />
      <WorkspaceCodeReviewDialogHost ref={codeReviewDialogRef} {...codeReviewDialog} />
      <input ref={importInputRef} className="workspace-import-input" type="file" accept=".json,.fusion.json,application/json" onChange={onImport} />
      <input ref={uploadFilesInputRef} className="workspace-import-input" type="file" multiple onChange={onUpload} />
      <input ref={(element) => assignDirectoryInput(uploadFolderInputRef, element)} className="workspace-import-input" type="file" multiple onChange={onUpload} />
      <input ref={chatFilesInputRef} data-action="attach-chat-files" className="workspace-import-input" type="file" multiple accept={CHAT_ATTACHMENT_ACCEPT} onChange={onChatAttachment} />
      <input ref={(element) => assignDirectoryInput(chatFolderInputRef, element)} data-action="attach-chat-folder" className="workspace-import-input" type="file" multiple accept={CHAT_ATTACHMENT_ACCEPT} onChange={onChatAttachment} />
      {notice && <div className="app-notice" role="status">{notice}</div>}
    </>
  );
}
