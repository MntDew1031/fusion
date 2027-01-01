// The proxy checks every destination. Without it Chromium has no way to any address, also on loopback.
export function chromiumNetworkArguments(proxyPort) {
  return [
    `--proxy-server=http://127.0.0.1:${proxyPort}`,
    "--proxy-bypass-list=<-loopback>",
    "--disable-quic",
    "--webrtc-ip-handling-policy=disable_non_proxied_udp",
  ];
}
