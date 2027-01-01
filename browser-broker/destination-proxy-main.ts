import { createDestinationProxy } from "./destination-proxy";

const port = Number(process.env.FUSION_BROWSER_PROXY_PORT);
if (!Number.isInteger(port) || port < 1 || port > 65_535) throw new Error("FUSION_BROWSER_PROXY_PORT is required.");
createDestinationProxy().listen(port, "127.0.0.1");
