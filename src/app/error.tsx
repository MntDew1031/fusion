"use client";

import { FusionGlyph } from "@/components/fusion-glyph";

export default function ErrorPage({ reset }: { reset: () => void }) {
  return (
    <main className="access-denied-shell">
      <section className="access-denied-card" aria-labelledby="error-title">
        <FusionGlyph size={48} />
        <h1 id="error-title">Fusion could not load this page</h1>
        <button type="button" className="access-denied-action" onClick={reset}>Try again</button>
      </section>
    </main>
  );
}
