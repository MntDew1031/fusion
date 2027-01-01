import { isIP } from "node:net";

const blockedHostnameSuffixes = [".internal", ".lan", ".local", ".localhost", ".home"];

function normalizeHostname(hostname: string) {
  return hostname.trim().toLowerCase().replace(/^\[|\]$/g, "").replace(/\.+$/, "");
}

function configuredPrivateHostAllowlist() {
  return new Set(
    (process.env.FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST ?? "")
      .split(",")
      .map((entry) => entry.trim().toLowerCase().replace(/\.$/, ""))
      .filter(Boolean),
  );
}

/** Whether the operator listed this private host, with or without its port. */
export function allowlisted(url: URL, allowlist = configuredPrivateHostAllowlist()) {
  const hostname = normalizeHostname(url.hostname);
  return allowlist.has(hostname) || allowlist.has(url.host.toLowerCase());
}

export type Range = readonly [prefix: readonly number[], bits: number];

// IANA special-purpose registries, as of January 2027. Multicast is a registry of its own.
const specialIpv4: readonly Range[] = [
  [[0], 8], [[10], 8], [[100, 64], 10], [[127], 8], [[169, 254], 16], [[172, 16], 12],
  [[192, 0, 0], 24], [[192, 0, 2], 24], [[192, 88, 99], 24], [[192, 168], 16],
  [[198, 18], 15], [[198, 51, 100], 24], [[203, 0, 113], 24], [[224], 4], [[240], 4],
];
const publicIpv6: Range = [[0x20], 3];
// Forms that carry an IPv4 address are refused as a whole: 2001::/23 covers Teredo, 2002::/16 is 6to4,
// and the mapped, compatible, translated and 64:ff9b forms lie outside the public range.
const specialIpv6: readonly Range[] = [
  [[0x20, 0x01, 0x00], 23], [[0x20, 0x01, 0x0d, 0xb8], 32], [[0x20, 0x02], 16], [[0x3f, 0xff, 0x00], 20],
];

export function inRange(address: readonly number[], [prefix, bits]: Range) {
  for (let index = 0; index * 8 < bits; index++) {
    const mask = (0xff << Math.max(0, 8 - (bits - index * 8))) & 0xff;
    if (((address[index] ^ (prefix[index] ?? 0)) & mask) !== 0) return false;
  }
  return true;
}

function ipv4Bytes(address: string) {
  return address.split(".").map(Number);
}

/** The 16 bytes of an address that `isIP` accepts as IPv6, or null if this parser disagrees. */
function ipv6Bytes(address: string) {
  const dotted = address.slice(address.lastIndexOf(":") + 1);
  const tail = isIP(dotted) === 4 ? ipv4Bytes(dotted) : [];
  const groups = tail.length ? address.slice(0, -dotted.length).replace(/([^:]):$/, "$1") : address;
  const halves = groups.split("::").map((half) => half.split(":").filter(Boolean)
    .flatMap((group) => { const value = Number.parseInt(group, 16); return [value >> 8, value & 0xff]; }));
  const head = halves[0], rest = [...(halves[1] ?? []), ...tail];
  const missing = 16 - head.length - rest.length;
  if (halves.length > 2 || missing < 0 || (halves.length === 1 && missing !== 0)) return null;
  return [...head, ...Array<number>(missing).fill(0), ...rest];
}

/** The 4 or 16 bytes of an address, without its zone, or null. */
export function addressBytes(address: string) {
  const plain = address.replace(/%.*$/, "");
  const family = isIP(plain);
  return family === 4 ? ipv4Bytes(plain) : family === 6 ? ipv6Bytes(plain) : null;
}

function blockedAddress(hostname: string) {
  // A URL host with a colon is an IPv6 address. Anything unreadable stays blocked.
  if (hostname.includes(":")) {
    const bytes = isIP(hostname) === 6 ? ipv6Bytes(hostname) : null;
    return !bytes || !inRange(bytes, publicIpv6) || specialIpv6.some((range) => inRange(bytes, range));
  }
  return isIP(hostname) === 4 && specialIpv4.some((range) => inRange(ipv4Bytes(hostname), range));
}

/**
 * Whether the browser may connect to an address that a name resolved to. `own` holds the browser's
 * own network addresses: those and loopback stay closed even for a host that the operator listed.
 */
export function browserAddressAllowed(address: string, listed: boolean, own: readonly string[]) {
  const bytes = addressBytes(address);
  if (!bytes || own.some((entry) => addressBytes(entry)?.join() === bytes.join())) return false;
  if (!listed) return !blockedAddress(address);
  // 0::/8 holds ::, ::1 and the forms that carry an IPv4 address.
  return bytes[0] !== 0 && !(bytes.length === 4 && bytes[0] === 127);
}

export function browserDestinationBlockReason(url: URL) {
  if (!/^https?:$/.test(url.protocol)) return "only HTTP(S) destinations are allowed";
  if (url.username || url.password) return "embedded credentials are not allowed";
  if (allowlisted(url)) return null;

  const hostname = normalizeHostname(url.hostname);
  if (!hostname) return "the destination host is missing";
  if (hostname === "localhost" || blockedHostnameSuffixes.some((suffix) => hostname.endsWith(suffix))) {
    return "local and private hostnames are blocked";
  }
  if (blockedAddress(hostname)) return "private and reserved network addresses are blocked";
  return null;
}

export function assertBrowserDestinationAllowed(destination: string | URL) {
  const url = destination instanceof URL ? destination : new URL(destination);
  const reason = browserDestinationBlockReason(url);
  if (reason) throw new Error(`Fusion blocked that browser destination because ${reason}.`);
  return url;
}

export function assertBrowserToolNetworkInput(toolName: string, input: Record<string, unknown>) {
  if (toolName !== "browser_navigate" && toolName !== "browser_tabs") return;
  if (typeof input.url !== "string" || !input.url.trim()) return;
  assertBrowserDestinationAllowed(input.url);
}
