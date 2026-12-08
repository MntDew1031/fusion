const HTTP_SCHEME = /^https?:\/\//i;
const EXPLICIT_SCHEME = /^[a-z][a-z\d+.-]*:/i;
const HOST_WITH_OPTIONAL_PATH = /^(?:localhost|\[[0-9a-f:]+\]|\d{1,3}(?:\.\d{1,3}){3}|(?:[a-z\d](?:[a-z\d-]*[a-z\d])?\.)+[a-z]{2,})(?::\d{1,5})?(?:[/?#]|$)/i;

export type BrowserNavigationResolution = {
  kind: "address" | "search";
  url: string;
};

export function resolveBrowserNavigation(input: string): BrowserNavigationResolution {
  const value = input.trim();
  if (!value) throw new Error("Enter a web address or search query.");

  if (HTTP_SCHEME.test(value)) return { kind: "address", url: value };
  if (EXPLICIT_SCHEME.test(value)) throw new Error("Fusion browser navigation supports HTTP(S) addresses only.");
  if (HOST_WITH_OPTIONAL_PATH.test(value)) return { kind: "address", url: `https://${value}` };

  const search = new URL("https://duckduckgo.com/");
  search.searchParams.set("q", value);
  return { kind: "search", url: search.href };
}
