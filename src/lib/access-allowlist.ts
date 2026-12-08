export type FusionAccessIdentity = {
  id: string;
  email: string;
};

export type FusionAccessAllowlist = {
  emails: ReadonlySet<string>;
  userIds: ReadonlySet<string>;
  configured: boolean;
};

type FusionAccessEnvironment = {
  FUSION_ACCESS_ALLOWED_EMAILS?: string;
  FUSION_ACCESS_ALLOWED_USER_IDS?: string;
};

function entries(value: string | undefined) {
  return (value ?? "")
    .split(/[\s,;]+/)
    .map((entry) => entry.trim())
    .filter(Boolean);
}

export function readFusionAccessAllowlist(
  environment: FusionAccessEnvironment = process.env as FusionAccessEnvironment,
): FusionAccessAllowlist {
  const emails = new Set(entries(environment.FUSION_ACCESS_ALLOWED_EMAILS).map((email) => email.toLowerCase()));
  const userIds = new Set(entries(environment.FUSION_ACCESS_ALLOWED_USER_IDS));
  return {
    emails,
    userIds,
    configured: emails.size > 0 || userIds.size > 0,
  };
}

export function isFusionIdentityAllowed(
  identity: FusionAccessIdentity,
  allowlist = readFusionAccessAllowlist(),
) {
  if (!allowlist.configured) return false;
  return allowlist.userIds.has(identity.id) || allowlist.emails.has(identity.email.trim().toLowerCase());
}
