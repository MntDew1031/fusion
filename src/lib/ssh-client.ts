import "server-only";

import { lookup } from "node:dns/promises";
import net from "node:net";
import path from "node:path";
import { Client, type ConnectConfig, type SFTPWrapper } from "ssh2";
import type { SshConnectionInput, StoredServerConnection } from "@/lib/server-connections";

export type SshConnectionErrorCode =
  | "network-unreachable"
  | "authentication-failed"
  | "host-key-changed"
  | "ssh-handshake-failed"
  | "workspace-unavailable";

export class SshConnectionError extends Error {
  readonly code: SshConnectionErrorCode;
  readonly hint: string;

  constructor(
    message: string,
    code: SshConnectionErrorCode,
    hint: string,
  ) {
    super(message);
    this.name = "SshConnectionError";
    this.code = code;
    this.hint = hint;
  }
}

export function sshConnectionErrorDetails(error: unknown) {
  return error instanceof SshConnectionError
    ? { code: error.code, hint: error.hint }
    : {};
}

function blockedAddress(address: string) {
  const normalized = address.toLowerCase();
  if (normalized === "::" || normalized === "::1" || normalized.startsWith("fe80:") || normalized.startsWith("ff")) return true;
  if (!net.isIPv4(address)) return false;
  const [first, second] = address.split(".").map(Number);
  return first === 0 || first === 127 || first >= 224 || (first === 169 && second === 254);
}

async function resolveAllowedHost(host: string) {
  const normalized = host.toLowerCase();
  if (["localhost", "0.0.0.0", "::", "::1"].includes(normalized) || normalized.startsWith("127.")) {
    throw new Error("Loopback SSH targets are blocked.");
  }
  if (normalized === "169.254.169.254" || normalized.startsWith("fe80:")) {
    throw new Error("Link-local and instance-metadata SSH targets are blocked.");
  }
  const allowlist = (process.env.FUSION_SSH_HOST_ALLOWLIST ?? "")
    .split(",")
    .map((entry) => entry.trim().toLowerCase())
    .filter(Boolean);
  if (allowlist.length && !allowlist.includes(normalized) && !allowlist.includes(`${normalized}:*`)) {
    throw new Error("That SSH host is not included in FUSION_SSH_HOST_ALLOWLIST.");
  }
  if (!net.isIP(host) && !/^[a-zA-Z0-9.-]+$/.test(host)) throw new Error("Enter a valid SSH host or IP address.");
  const addresses = net.isIP(host) ? [{ address: host }] : await lookup(host, { all: true, verbatim: true });
  if (!addresses.length || addresses.some(({ address }) => blockedAddress(address))) {
    throw new Error("The SSH host resolved to a blocked loopback, link-local, metadata, or multicast address.");
  }
  return addresses[0].address;
}

async function connectConfig(input: SshConnectionInput | StoredServerConnection, acceptUnknownHost: boolean) {
  const resolvedHost = await resolveAllowedHost(input.host);
  let observedFingerprint = "";
  const config: ConnectConfig = {
    host: resolvedHost,
    port: input.port,
    username: input.username,
    readyTimeout: 12_000,
    keepaliveInterval: 8_000,
    keepaliveCountMax: 2,
    hostHash: "sha256",
    hostVerifier: (fingerprint: string) => {
      observedFingerprint = `SHA256:${fingerprint}`;
      return acceptUnknownHost || observedFingerprint === input.fingerprint;
    },
  };
  if (input.authType === "password") config.password = input.password;
  else {
    config.privateKey = input.privateKey;
    if (input.passphrase) config.passphrase = input.passphrase;
  }
  return { config, getFingerprint: () => observedFingerprint };
}

function probeTcp(host: string, port: number) {
  return new Promise<number>((resolve, reject) => {
    const socket = new net.Socket();
    const startedAt = Date.now();
    const finish = (callback: () => void) => {
      socket.removeAllListeners();
      socket.destroy();
      callback();
    };
    socket.setTimeout(6_000);
    socket.once("connect", () => finish(() => resolve(Date.now() - startedAt)));
    socket.once("timeout", () => finish(() => reject(new SshConnectionError(
      `Fusion cannot reach ${host}:${port} from its runtime.`,
      "network-unreachable",
      `Allow TCP ${port} from the Fusion workload in Kubernetes or Cilium, then check the target firewall.`,
    ))));
    socket.once("error", (error: NodeJS.ErrnoException) => finish(() => reject(new SshConnectionError(
      `Fusion cannot open ${host}:${port}${error.code ? ` (${error.code})` : ""}.`,
      "network-unreachable",
      `Confirm the SSH daemon is listening on TCP ${port} and that cluster egress and the target firewall allow it.`,
    ))));
    socket.connect(port, host);
  });
}

function normalizedConnectionError(error: unknown, host: string, port: number) {
  if (error instanceof SshConnectionError) return error;
  const candidate = error as Error & { level?: string; code?: string };
  const message = candidate?.message ?? "The SSH connection failed.";
  if (/verification failed|host key/i.test(message)) {
    return new SshConnectionError(
      "The SSH host key no longer matches the trusted fingerprint.",
      "host-key-changed",
      "Verify the server was rebuilt or intentionally changed before removing and recreating this connection.",
    );
  }
  if (candidate?.level === "client-authentication" || /authentication methods failed|all configured authentication/i.test(message)) {
    return new SshConnectionError(
      "SSH authentication failed.",
      "authentication-failed",
      "Check the username and password, or use a private key accepted by the server.",
    );
  }
  return new SshConnectionError(
    `SSH negotiation with ${host}:${port} failed: ${message}`,
    "ssh-handshake-failed",
    "Confirm this port serves OpenSSH and that any proxy or intrusion-prevention service allows the Fusion runtime.",
  );
}

export async function withSshClient<T>(
  input: SshConnectionInput | StoredServerConnection,
  acceptUnknownHost: boolean,
  operation: (client: Client, fingerprint: string, timing: { tcpMs?: number; sshMs: number }) => Promise<T>,
  options: { diagnoseReachability?: boolean } = {},
) {
  const { config, getFingerprint } = await connectConfig(input, acceptUnknownHost);
  const tcpMs = options.diagnoseReachability ? await probeTcp(String(config.host), Number(config.port)) : undefined;
  const client = new Client();
  const sshStartedAt = Date.now();
  try {
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("SSH connection timed out.")), 15_000);
      client.once("ready", () => { clearTimeout(timer); resolve(); });
      client.once("error", (error) => { clearTimeout(timer); reject(error); });
      client.connect(config);
    });
  } catch (error) {
    client.end();
    throw normalizedConnectionError(error, input.host, input.port);
  }
  try {
    return await operation(client, getFingerprint(), { tcpMs, sshMs: Date.now() - sshStartedAt });
  } finally {
    client.end();
  }
}

export function getSftp(client: Client) {
  return new Promise<SFTPWrapper>((resolve, reject) => client.sftp((error, sftp) => error ? reject(error) : resolve(sftp)));
}

export function sftpRealpath(sftp: SFTPWrapper, target: string) {
  return new Promise<string>((resolve, reject) => sftp.realpath(target, (error, resolved) => error ? reject(error) : resolve(resolved)));
}

export function remotePath(root: string, input = ".") {
  const normalized = input.replaceAll("\\", "/").replace(/^\.\//, "");
  if (normalized.startsWith("/") || normalized.split("/").includes("..") || normalized.includes("\0")) {
    throw new Error("Remote workspace paths must remain inside the configured root.");
  }
  return path.posix.join(root, normalized || ".");
}

export async function testSshConnection(input: SshConnectionInput, expectedFingerprint?: string) {
  return withSshClient(input, !expectedFingerprint, async (client, fingerprint, timing) => {
    if (expectedFingerprint && fingerprint !== expectedFingerprint) {
      throw new SshConnectionError(
        "The SSH host key changed. Refusing to save the connection.",
        "host-key-changed",
        "Verify the new fingerprint out of band before removing and recreating the saved server.",
      );
    }
    const sftp = await getSftp(client);
    let rootPath: string;
    try {
      rootPath = await sftpRealpath(sftp, input.rootPath);
    } catch {
      throw new SshConnectionError(
        `The workspace directory '${input.rootPath}' is not available to this SSH user.`,
        "workspace-unavailable",
        "Check the directory path and confirm the SSH user can traverse it.",
      );
    }
    return { online: true, fingerprint, rootPath, timing };
  }, { diagnoseReachability: true });
}
