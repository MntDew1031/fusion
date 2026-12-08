import type { EditorFile } from "@/lib/editor-types";

export interface BrowserPaneIsolationProps {
  readonly active: boolean;
  readonly order: number;
  readonly size: number;
  readonly threadId: string;
  readonly workspaceKey: string;
  readonly splitView: boolean;
  readonly codeWorkspaceEnabled: boolean;
  readonly onClose: () => void;
  readonly onToggleSplit: () => void;
}

export function browserPaneIsolationEqual(
  previous: BrowserPaneIsolationProps,
  next: BrowserPaneIsolationProps,
) {
  return previous.active === next.active
    && previous.order === next.order
    && previous.size === next.size
    && previous.threadId === next.threadId
    && previous.workspaceKey === next.workspaceKey
    && previous.splitView === next.splitView
    && previous.codeWorkspaceEnabled === next.codeWorkspaceEnabled
    && previous.onClose === next.onClose
    && previous.onToggleSplit === next.onToggleSplit;
}

export interface AuxiliaryEditorPaneIsolationProps {
  readonly active: boolean;
  readonly order: number;
  readonly size: number;
  readonly files: readonly unknown[];
  readonly workspaceLabel: string;
  readonly density: string;
  readonly onChange: (path: string, content: string) => void;
  readonly onSave: (path: string) => Promise<void>;
  readonly onClose: () => void;
}

export function auxiliaryEditorPaneIsolationEqual(
  previous: AuxiliaryEditorPaneIsolationProps,
  next: AuxiliaryEditorPaneIsolationProps,
) {
  return previous.active === next.active
    && previous.order === next.order
    && previous.size === next.size
    && previous.files === next.files
    && previous.workspaceLabel === next.workspaceLabel
    && previous.density === next.density
    && previous.onChange === next.onChange
    && previous.onSave === next.onSave
    && previous.onClose === next.onClose;
}

export interface AuxiliaryChatPaneIsolationProps {
  readonly active: boolean;
  readonly order: number;
  readonly size: number;
  readonly threadId: string;
  readonly threads: readonly unknown[];
  readonly transport: unknown;
  readonly resourceId: string;
  readonly files: readonly unknown[];
  readonly displayName: string;
  readonly onThreadChange: (threadId: string) => void;
  readonly onClose: () => void;
}

export function auxiliaryChatPaneIsolationEqual(
  previous: AuxiliaryChatPaneIsolationProps,
  next: AuxiliaryChatPaneIsolationProps,
) {
  return previous.active === next.active
    && previous.order === next.order
    && previous.size === next.size
    && previous.threadId === next.threadId
    && previous.threads === next.threads
    && previous.transport === next.transport
    && previous.resourceId === next.resourceId
    && previous.files === next.files
    && previous.displayName === next.displayName
    && previous.onThreadChange === next.onThreadChange
    && previous.onClose === next.onClose;
}

export interface PrimaryEditorPaneIsolationProps {
  readonly file: EditorFile;
  readonly density: string;
  readonly onMount: unknown;
  readonly onChange: (content: string) => void;
}

export function primaryEditorPaneIsolationEqual(
  previous: PrimaryEditorPaneIsolationProps,
  next: PrimaryEditorPaneIsolationProps,
) {
  return previous.file.path === next.file.path
    && previous.file.language === next.file.language
    && previous.file.content === next.file.content
    && previous.file.version === next.file.version
    && previous.density === next.density
    && previous.onMount === next.onMount
    && previous.onChange === next.onChange;
}
