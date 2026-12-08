import { NativeAuthStore } from "../src/lib/native-auth/store";
import { createClient } from "@libsql/client";
let input = "";
for await (const chunk of process.stdin) input += chunk;
const request = JSON.parse(input);
const store = await NativeAuthStore.open({ url: process.env.NATIVE_TEST_URL!, issuer: process.env.NATIVE_TEST_ISSUER!, now: () => Number(process.env.NATIVE_TEST_NOW) });
try {
  if (process.env.NATIVE_TEST_ACTION === "crash-before-commit") {
    const client = createClient({ url: process.env.NATIVE_TEST_URL! });
    await client.execute("BEGIN IMMEDIATE");
    await client.execute({ sql: "INSERT INTO native_admission(key, count, expires_at) VALUES ('uncommitted-process-fixture', 1, ?)", args: [Number(process.env.NATIVE_TEST_NOW) + 60_000] });
    process.stdout.write(JSON.stringify({ ok: true }));
    process.exit(0); // Deliberately no COMMIT, ROLLBACK, or close: OS teardown is the fixture.
  } else if (process.env.NATIVE_TEST_ACTION === "cancel") { await store.cancel({ protocolVersion: request.protocolVersion, transactionId: request.transactionId, codeVerifier: request.codeVerifier }); process.stdout.write(JSON.stringify({ ok: true })); }
  else { const result = await store.exchange(request, async (identity) => identity); process.stdout.write(JSON.stringify({ ok: true, token: result.accessToken })); }
} catch { process.stdout.write(JSON.stringify({ ok: false })); }
finally { await store.close(); }
