"use client";

import { useEffect } from "react";
import {
  recordBrowserRenderCommit,
  type RenderDiagnosticSurface,
} from "@/lib/render-commit-diagnostics";

/** Records content-free React commit counts for signed-in render-isolation QA. */
export function useRenderCommitDiagnostic(surface: RenderDiagnosticSurface) {
  useEffect(() => {
    recordBrowserRenderCommit(surface);
  });
}

