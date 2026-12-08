export const SHARE_CAPABILITY = "share-v1";
export const SHARE_DISABLED = { error: { code: "share_disabled", message: "Hosted sharing and citation controls are disabled." } } as const;

export function shareEnabled() {
  return process.env.FUSION_SHARE_ENABLED === "true";
}
