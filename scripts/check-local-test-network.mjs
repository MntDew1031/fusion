import { readFile, unlink } from "node:fs/promises";

export default async function checkLocalTestNetwork() {
  const path = process.env.FUSION_TEST_NETWORK_REPORT;
  if (!path) return;
  let report;
  try {
    report = await readFile(path, "utf8");
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
    return;
  }
  await unlink(path);
  throw new Error(report.trim());
}
