const dnsLabel = "[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?";
const controlNodeOrigin = new RegExp(`^https://${dnsLabel}\\.${dnsLabel}\\.ts\\.net$`);

export function testNodeOrigin(value: string | undefined) {
  const match = /^https?:\/\/127\.0\.0\.1:([1-9][0-9]{0,4})$/.exec(value ?? "");
  return match && Number(match[1]) <= 65535 && new URL(match[0]).origin === match[0] ? match[0] : undefined;
}

export function webNodeOrigin(value: string, fixtureOrigin?: string) {
  if (value === testNodeOrigin(fixtureOrigin) || (controlNodeOrigin.test(value) && URL.parse(value)?.origin === value)) return value;
  return undefined;
}
