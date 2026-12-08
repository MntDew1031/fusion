import path from "node:path";
import { pathToFileURL } from "node:url";

const sourceRoot = path.resolve(process.cwd(), "src");

export function resolve(specifier, context, nextResolve) {
  if (specifier === "server-only") {
    return { url: "data:text/javascript,export%20default%20{}", shortCircuit: true };
  }
  let candidate = specifier;
  if (specifier.startsWith("@/")) {
    candidate = pathToFileURL(path.join(sourceRoot, specifier.slice(2))).href;
  }
  try {
    return nextResolve(candidate, context);
  } catch (error) {
    if (error?.code !== "ERR_MODULE_NOT_FOUND" || /\.[cm]?[jt]sx?$/.test(candidate)) throw error;
    return nextResolve(`${candidate}.ts`, context);
  }
}
