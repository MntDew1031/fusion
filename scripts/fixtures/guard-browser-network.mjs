import { installLocalTestNetworkGuard } from "../local-test-network.mjs";

installLocalTestNetworkGuard((process.env.FUSION_TEST_BROWSER_PORTS ?? "").split(",").filter(Boolean));
