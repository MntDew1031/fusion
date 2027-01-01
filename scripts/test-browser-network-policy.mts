import assert from "node:assert/strict";
import {
  assertBrowserDestinationAllowed,
  assertBrowserToolNetworkInput,
  browserDestinationBlockReason,
} from "../src/lib/browser-network-policy";

for (const destination of [
  "http://localhost:3000",
  "http://127.0.0.1",
  "http://10.0.0.4",
  "http://172.16.0.1",
  "http://10.168.1.146:31031/v1",
  "http://169.254.169.254/latest/meta-data",
  "http://[::1]",
  "http://[fd00::1]",
  "http://service.ai-stack.svc.cluster.local",
  "file:///etc/passwd",
]) {
  assert.throws(() => assertBrowserDestinationAllowed(destination), /Fusion blocked that browser destination/);
}

assert.equal(browserDestinationBlockReason(new URL("https://example.com/docs")), null);
assert.equal(assertBrowserDestinationAllowed("https://example.com/docs").hostname, "example.com");
assert.doesNotThrow(() => assertBrowserToolNetworkInput("browser_click", { target: "button" }));
assert.throws(
  () => assertBrowserToolNetworkInput("browser_tabs", { action: "new", url: "http://metadata.google.internal" }),
  /blocked/,
);

const wronglyAllowed: string[] = [], wronglyBlocked: string[] = [];
const allowed = (host: string) => browserDestinationBlockReason(new URL(`http://${host}/`)) === null;

// First and last address of every range that is not public, written the ways a URL accepts.
for (const host of [
  "0.0.0.0", "0.255.255.255", "10.0.0.0", "10.255.255.255", "100.64.0.0", "100.127.255.255", "127.0.0.0", "127.255.255.255",
  "169.254.0.0", "169.254.255.255", "172.16.0.0", "172.31.255.255", "192.0.0.0", "192.0.0.255", "192.0.2.0", "192.0.2.255",
  "192.88.99.0", "192.88.99.255", "192.168.0.0", "192.168.255.255", "198.18.0.0", "198.19.255.255", "198.51.100.0", "198.51.100.255",
  "203.0.113.0", "203.0.113.255", "224.0.0.0", "239.255.255.255", "240.0.0.0", "255.255.255.255",
  "2130706433", "0x7f.1", "0177.0.0.1", "127.1", "127.0.0.1.", "localhost.", "a.localhost", "metadata.google.internal.",
]) if (allowed(host)) wronglyAllowed.push(host);

// An IPv4 address inside an IPv6 address is refused in every form, also a public one.
for (const ipv4 of ["127.0.0.1", "10.20.0.1", "172.18.0.2", "192.168.50.1", "169.254.169.254", "93.184.215.14"]) {
  const [a, b, c, d] = ipv4.split(".").map(Number);
  const high = ((a << 8) | b).toString(16), low = ((c << 8) | d).toString(16);
  const flipped = [(((a << 8) | b) ^ 0xffff).toString(16), (((c << 8) | d) ^ 0xffff).toString(16)].join(":");
  for (const host of [
    `[::ffff:${ipv4}]`, `[::ffff:${high}:${low}]`, `[0:0:0:0:0:ffff:${high}:${low}]`, `[::FFFF:${ipv4}]`, `[::${ipv4}]`,
    `[::ffff:0:${ipv4}]`, `[64:ff9b::${ipv4}]`, `[64:ff9b:1::${ipv4}]`, `[2002:${high}:${low}::]`, `[2002:${high}:${low}::1]`,
    `[2001:0:4136:e378:8000:63bf:${flipped}]`,
  ]) if (allowed(host)) wronglyAllowed.push(host);
}
for (const host of [
  "[::]", "[::1]", "[::2]", "[0:0:0:0:0:0:0:1]", "[100::1]", "[100:0:0:1::1]", "[1fff:ffff::1]", "[2001::1]", "[2001:1ff:ffff::1]", "[2001:2::1]", "[2001:10::1]",
  "[2001:20::1]", "[2001:db8::1]", "[2001:db8:ffff::1]", "[2002::1]", "[3fff::1]", "[3fff:fff::1]", "[4000::1]", "[5f00::1]",
  "[fc00::1]", "[fdff::1]", "[fe80::1]", "[febf::1]", "[fec0::1]", "[feff::1]", "[ff02::1]",
]) if (allowed(host)) wronglyAllowed.push(host);

// Public neighbours of those ranges keep working.
for (const host of [
  "1.1.1.1", "9.255.255.255", "11.0.0.0", "100.63.255.255", "100.128.0.0", "126.255.255.255", "128.0.0.0", "169.253.255.255", "169.255.0.0",
  "172.15.255.255", "172.32.0.0", "192.0.1.1", "192.0.3.1", "192.88.98.1", "192.167.255.255", "192.169.0.0", "198.17.255.255", "198.20.0.0",
  "198.51.99.1", "198.51.101.1", "203.0.112.1", "203.0.114.1", "223.255.255.255", "example.com", "fd.example.com", "ff02.example.com",
  "[2000::1]", "[2001:200::1]", "[2001:4860:4860::8888]", "[2001:db7::1]", "[2001:db9::1]", "[2003::1]", "[2606:4700:4700::1111]", "[2a00:1450:4001::1]", "[3ffe::1]", "[3fff:1000::1]",
]) if (!allowed(host)) wronglyBlocked.push(host);
assert.deepEqual({ wronglyAllowed, wronglyBlocked }, { wronglyAllowed: [], wronglyBlocked: [] });

process.env.FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST = "10.168.1.146:31031,devbox.local";
assert.equal(browserDestinationBlockReason(new URL("http://10.168.1.146:31031/v1")), null);
assert.equal(browserDestinationBlockReason(new URL("https://devbox.local")), null);
assert.ok(browserDestinationBlockReason(new URL("http://[::ffff:10.168.1.146]:31031/v1")), "an exception covers only the address as written");
process.env.FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST = "fd00::5,[fd00::6]:8080";
assert.equal(browserDestinationBlockReason(new URL("http://[fd00::5]")), null);
assert.equal(browserDestinationBlockReason(new URL("http://[fd00::6]:8080")), null);
assert.ok(browserDestinationBlockReason(new URL("http://[fd00::6]:8081")));
delete process.env.FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST;

console.log("browser destination network policy regression passed");
