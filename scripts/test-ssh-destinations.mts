import assert from "node:assert/strict";
import { test } from "node:test";
import { resolveAllowedHost } from "../src/lib/ssh-client";

// Only the check runs. Nothing is connected, and names get made-up answers.
const answer = (...addresses: string[]) => (async () => addresses.map((address) => ({ address, family: address.includes(":") ? 6 : 4 }))) as never;
const allowed = (host: string, ...addresses: string[]) => resolveAllowedHost(host, answer(...addresses)).then(() => true, () => false);

const refused = [
  "0.0.0.0", "0.1.2.3", "127.0.0.1", "127.9.9.9", "169.254.0.1", "169.254.169.254", "224.0.0.1", "240.0.0.1", "255.255.255.255",
  "::", "::1", "0:0:0:0:0:0:0:0", "0:0:0:0:0:0:0:1", "0::1", "fe80::1", "fe80::1%en0", "fe90::1", "febf::1", "ff02::1", "fd00:ec2::254",
];
const inside = ["127.0.0.1", "0.0.0.0", "169.254.169.254", "224.0.0.1"].flatMap((ipv4) => {
  const [a, b, c, d] = ipv4.split(".").map(Number), high = (a << 8 | b).toString(16), low = (c << 8 | d).toString(16);
  return [`::ffff:${ipv4}`, `::FFFF:${high}:${low}`, `0:0:0:0:0:ffff:${high}:${low}`, `::${ipv4}`, `::ffff:0:${high}:${low}`, `64:ff9b::${high}:${low}`, `64:ff9b:1::${high}:${low}`, `2002:${high}:${low}::1`,
    `2001:0:1:2:3:4:${(0xffff ^ (a << 8 | b)).toString(16)}:${(0xffff ^ (c << 8 | d)).toString(16)}`];
});
const open = ["10.0.0.4", "172.16.0.9", "192.168.50.105", "100.64.1.2", "8.8.8.8", "fd00::5", "fd7a:115c:a1e0::1", "2606:4700::1111", "::ffff:192.168.50.105", "64:ff9b::808:808"];

test("loopback, link-local, metadata, multicast and unspecified addresses are refused in every form", async () => {
  const wrong: string[] = [];
  for (const address of [...refused, ...inside]) {
    if (await allowed(address)) wrong.push(address);
    if (await allowed("server.example", address)) wrong.push(`name to ${address}`);
    if (await allowed("server.example", "192.168.50.105", address)) wrong.push(`name to a home address and ${address}`);
  }
  assert.deepEqual(wrong, []);
});

test("names and short forms of loopback are refused", async () => {
  for (const host of ["localhost", "LOCALHOST", "127.1", "2130706433", "localhost.", "a.localhost"]) assert.equal(await allowed(host, "127.0.0.1"), false, host);
  assert.equal(await allowed("empty.example"), false);
});

test("home, private and public servers stay allowed", async () => {
  for (const address of open) {
    assert.equal(await allowed(address), true, address);
    assert.equal(await resolveAllowedHost("server.example", answer(address)), address);
  }
});

test("the operator's list still decides first", async () => {
  process.env.FUSION_SSH_HOST_ALLOWLIST = "192.168.50.105,::ffff:127.0.0.1,dev.example";
  try {
    assert.deepEqual([await allowed("192.168.50.105"), await allowed("192.168.50.106"), await allowed("::ffff:127.0.0.1"), await allowed("dev.example", "10.0.0.4"), await allowed("dev.example", "::1")], [true, false, false, true, false]);
  } finally { delete process.env.FUSION_SSH_HOST_ALLOWLIST; }
});
