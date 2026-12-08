// Loaded only by the diagnostic test child; production IPC cannot select this transport.
const port = Number(process.env.FUSION_CLI_TEST_FIXTURE_PORT);
if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error("Invalid fixture port");
const originalFetch = globalThis.fetch;
globalThis.fetch = (input, init) => {
  const target = input instanceof Request ? input.url : String(input);
  const hosted = target === "https://api.openai.com/v1/chat/completions"
    || target === "https://openrouter.ai/api/v1/chat/completions";
  const local = target === `http://127.0.0.1:${port}/v1/chat/completions`;
  if (!hosted && !local) throw new Error("Unexpected diagnostic test destination");
  return originalFetch(hosted ? `http://127.0.0.1:${port}/v1/chat/completions` : input, init);
};
