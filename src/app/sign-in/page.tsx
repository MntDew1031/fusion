import { FusionGlyph } from "@/components/fusion-glyph";

export const dynamic = "force-dynamic";

export default function SignInPage() {
  return (
    <main className="access-denied-shell">
      <section className="access-denied-card" aria-labelledby="sign-in-title">
        <FusionGlyph size={48} />
        <h1 id="sign-in-title">Sign in to Fusion</h1>
        <p>Open your chats, Memory Vault, and Browser.</p>
        <a className="access-denied-action" href="/sign-in/start">Continue to sign in</a>
      </section>
    </main>
  );
}
