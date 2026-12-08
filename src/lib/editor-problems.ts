export interface EditorProblem {
  readonly id: string;
  readonly path: string;
  readonly severity: "error" | "warning" | "info" | "hint";
  readonly message: string;
  readonly source: string;
  readonly line: number;
  readonly column: number;
  readonly endLine: number;
  readonly endColumn: number;
}

export interface EditorProblemCounts {
  readonly errors: number;
  readonly warnings: number;
  readonly total: number;
}

