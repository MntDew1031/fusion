import { registerHooks } from "node:module";
import { resolve } from "./ts-test-loader.mjs";

registerHooks({ resolve });
