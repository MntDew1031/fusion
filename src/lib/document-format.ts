import type { Plugin } from "prettier";

export interface DocumentFormatResult {
  content: string;
  formatter: "prettier";
}

interface FormatProfile {
  parser: string;
  loadPlugins: () => Promise<Plugin[]>;
}

const withDefault = <T,>(module: { default: T }): T => module.default;

const FORMAT_PROFILES: Readonly<Record<string, FormatProfile>> = {
  javascript: {
    parser: "babel",
    loadPlugins: async () => {
      const [babel, estree] = await Promise.all([
        import("prettier/plugins/babel"),
        import("prettier/plugins/estree"),
      ]);
      return [withDefault(babel), withDefault(estree)];
    },
  },
  typescript: {
    parser: "typescript",
    loadPlugins: async () => {
      const [typescript, estree] = await Promise.all([
        import("prettier/plugins/typescript"),
        import("prettier/plugins/estree"),
      ]);
      return [withDefault(typescript), withDefault(estree)];
    },
  },
  json: {
    parser: "json",
    loadPlugins: async () => {
      const [babel, estree] = await Promise.all([
        import("prettier/plugins/babel"),
        import("prettier/plugins/estree"),
      ]);
      return [withDefault(babel), withDefault(estree)];
    },
  },
  css: {
    parser: "css",
    loadPlugins: async () => [withDefault(await import("prettier/plugins/postcss"))],
  },
  scss: {
    parser: "scss",
    loadPlugins: async () => [withDefault(await import("prettier/plugins/postcss"))],
  },
  less: {
    parser: "less",
    loadPlugins: async () => [withDefault(await import("prettier/plugins/postcss"))],
  },
  html: {
    parser: "html",
    loadPlugins: async () => [withDefault(await import("prettier/plugins/html"))],
  },
  markdown: {
    parser: "markdown",
    loadPlugins: async () => [withDefault(await import("prettier/plugins/markdown"))],
  },
  yaml: {
    parser: "yaml",
    loadPlugins: async () => [withDefault(await import("prettier/plugins/yaml"))],
  },
};

export function canFormatDocument(language: string): boolean {
  return language in FORMAT_PROFILES;
}

export async function formatDocument(content: string, language: string): Promise<DocumentFormatResult> {
  const profile = FORMAT_PROFILES[language];
  if (!profile) throw new Error(`Fusion does not have a formatter for ${language} files yet.`);
  const [{ format }, plugins] = await Promise.all([
    import("prettier/standalone"),
    profile.loadPlugins(),
  ]);
  return {
    content: await format(content, {
      parser: profile.parser,
      plugins,
      printWidth: 100,
      tabWidth: 2,
      useTabs: false,
      semi: true,
      singleQuote: false,
      trailingComma: "all",
    }),
    formatter: "prettier",
  };
}
