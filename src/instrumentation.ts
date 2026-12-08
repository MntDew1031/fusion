export async function register() {
  if (process.env.NEXT_RUNTIME === "nodejs") {
    const { reconcileMemoryVaults } = await import("./lib/memory-vault");
    const blockedVaults = await reconcileMemoryVaults();
    if (blockedVaults) console.warn(`Memory Vault recovery needs review for ${blockedVaults} owner(s).`);
    const { webCodeWorkspaceEnabled } = await import("./lib/web-code-workspace");
    const { workosConfigured } = await import("./lib/workos");
    if (!webCodeWorkspaceEnabled() || !workosConfigured() || !process.env.FUSION_WORKSPACE_ROOT) return;
    const { hostedWorkspaceStore } = await import("./lib/hosted-workspace");
    const blockedOwners = await (await hostedWorkspaceStore()).reconcile();
    if (blockedOwners) console.warn(`Hosted workspace recovery needs review for ${blockedOwners} owner(s).`);
  }
}
