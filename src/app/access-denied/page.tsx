import { FusionMark } from "@/components/fusion-mark";
import { withAuth } from "@workos-inc/authkit-nextjs";

export default async function AccessDeniedPage() {
  const user = await withAuth().then((auth) => auth.user).catch(() => null);
  return (
    <main className="access-denied-shell">
      <section className="access-denied-card" aria-labelledby="access-denied-title">
        <FusionMark size={48} />
        <h1 id="access-denied-title">This workspace is private.</h1>
        {user && <p>Signed in as <strong>{user.email}</strong>.</p>}
        <p role="alert">
          {user ? "This account is not on this server's access list." : "Your session expired. Sign in again."} No workspace data was loaded.
        </p>
        {user && <p className="access-denied-help">Use an approved account or ask the server operator to grant access.</p>}
        {user ? <a className="access-denied-action" href="/sign-out">Sign out</a> : <a className="access-denied-action" href="/sign-in">Sign in again</a>}
      </section>
    </main>
  );
}
