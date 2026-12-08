import Link from "next/link";
import { FusionGlyph } from "@/components/fusion-glyph";

export default function NotFound() {
  return (
    <main className="access-denied-shell">
      <section className="access-denied-card" aria-labelledby="not-found-title">
        <FusionGlyph size={48} />
        <h1 id="not-found-title">Page not found</h1>
        <p>This page may have moved, expired, or been removed.</p>
        <Link className="access-denied-action" href="/">Open Fusion</Link>
      </section>
    </main>
  );
}
