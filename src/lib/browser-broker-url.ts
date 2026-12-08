/** Build a broker URL without folding query parameters into the pathname. */
export function browserBrokerRequestUrl(base: string | URL, path: string) {
  const root = new URL(base);
  root.pathname = `${root.pathname.replace(/\/+$/, "")}/`;
  root.search = "";
  root.hash = "";
  return new URL(path.replace(/^\/+/, ""), root);
}
