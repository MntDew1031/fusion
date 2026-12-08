export interface WorkspaceFileGlyphProps {
  language: string;
}

export function WorkspaceFileGlyph({ language }: WorkspaceFileGlyphProps) {
  const label = language === "typescript"
    ? "TS"
    : language === "css"
      ? "#"
      : language === "markdown"
        ? "M↓"
        : "<>";

  return <span className={`file-glyph file-${language}`}>{label}</span>;
}
