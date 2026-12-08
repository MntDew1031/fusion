export type FusionProfile = {
  displayName: string;
  handle: string;
  bio: string;
  accent: string;
  avatarUrl: string;
};

export type ActivityMap = Record<string, number>;

export const DEFAULT_PROFILE: FusionProfile = {
  displayName: "Fusion Developer",
  handle: "local-user",
  bio: "Building with local and hosted models.",
  accent: "#a970ff",
  avatarUrl: "",
};

type ProfileIdentity = {
  firstName?: string | null;
  lastName?: string | null;
  email?: string | null;
} | null;

function readableEmailName(email: string): string {
  return email
    .split("@", 1)[0]
    .split(/[._-]+/)
    .filter(Boolean)
    .map((part) => part.slice(0, 1).toUpperCase() + part.slice(1))
    .join(" ");
}

export function defaultProfileForIdentity(identity: ProfileIdentity): FusionProfile {
  if (!identity) return { ...DEFAULT_PROFILE };
  const email = identity.email?.trim() ?? "";
  const identityName = [identity.firstName, identity.lastName]
    .map((part) => part?.trim())
    .filter(Boolean)
    .join(" ");
  const emailHandle = email.split("@", 1)[0].replace(/[^a-zA-Z0-9-_]/g, "");
  return {
    ...DEFAULT_PROFILE,
    displayName: identityName || readableEmailName(email) || DEFAULT_PROFILE.displayName,
    handle: emailHandle || DEFAULT_PROFILE.handle,
  };
}

export function activityDateKey(date = new Date()) {
  return date.toISOString().slice(0, 10);
}

export function recordActivity(activity: ActivityMap, amount = 1) {
  const key = activityDateKey();
  return { ...activity, [key]: (activity[key] ?? 0) + amount };
}
