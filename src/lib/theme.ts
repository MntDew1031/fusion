export const THEME_STORAGE_KEY = "fusion:appearance";
export const APPEARANCES = ["system", "light", "dark"] as const;
export type Appearance = (typeof APPEARANCES)[number];

// Runs during HTML parsing before the browser can paint the page body.
export const APPEARANCE_BOOTSTRAP = `(() => {
  const key = ${JSON.stringify(THEME_STORAGE_KEY)};
  const apply = (value) => {
    if (value === "light" || value === "dark") {
      document.documentElement.dataset.theme = value;
    } else {
      delete document.documentElement.dataset.theme;
    }
  };
  try {
    apply(localStorage.getItem(key));
    addEventListener("storage", (event) => {
      if (event.storageArea === localStorage && (event.key === key || event.key === null)) {
        apply(event.key === null ? null : event.newValue);
      }
    });
  } catch {
    // The browser's system theme still applies when storage is unavailable.
  }
})();`;

export function getAppearance(): Appearance {
  const theme = document.documentElement.dataset.theme;
  return theme === "light" || theme === "dark" ? theme : "system";
}

export function setAppearance(appearance: Appearance): void {
  if (appearance === "system") {
    delete document.documentElement.dataset.theme;
  } else {
    document.documentElement.dataset.theme = appearance;
  }
  try {
    localStorage.setItem(THEME_STORAGE_KEY, appearance);
  } catch {
    // Keep the current page's appearance when the browser blocks persistence.
  }
}

export function subscribeAppearance(onChange: () => void): () => void {
  const observer = new MutationObserver(onChange);
  observer.observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"] });
  return () => observer.disconnect();
}
