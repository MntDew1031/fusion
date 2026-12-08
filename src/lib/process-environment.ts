import "server-only";

const inheritedKeys = [
  "PATH",
  "HOME",
  "LANG",
  "LC_ALL",
  "TZ",
  "HTTP_PROXY",
  "HTTPS_PROXY",
  "NO_PROXY",
  "http_proxy",
  "https_proxy",
  "no_proxy",
  "SSL_CERT_FILE",
  "NODE_EXTRA_CA_CERTS",
] as const;

export function safeChildProcessEnvironment(): NodeJS.ProcessEnv {
  const environment: NodeJS.ProcessEnv = {
    CI: "true",
    NODE_ENV: process.env.NODE_ENV ?? "production",
    NO_COLOR: "1",
    TERM: "dumb",
    TMPDIR: "/tmp",
  };

  for (const key of inheritedKeys) {
    const value = process.env[key];
    if (value) environment[key] = value;
  }

  return environment;
}
