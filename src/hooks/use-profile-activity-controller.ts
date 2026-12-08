"use client";

import { useCallback, useEffect, useRef, useState } from "react";

import {
  defaultProfileForIdentity,
  recordActivity,
  type ActivityMap,
  type FusionProfile,
} from "@/lib/profile";

export interface ProfileActivityControllerOptions {
  identity: Parameters<typeof defaultProfileForIdentity>[0];
  hydrated: boolean;
  profileStorageKey: string;
  activityStorageKey: string;
}

export interface ProfileActivityController {
  profile: FusionProfile;
  activity: ActivityMap;
  saveProfile: (profile: FusionProfile) => void;
  recordActivity: (amount?: number) => void;
}

export function useProfileActivityController({
  identity,
  hydrated,
  profileStorageKey,
  activityStorageKey,
}: ProfileActivityControllerOptions): ProfileActivityController {
  const [profile, setProfile] = useState<FusionProfile>(() => defaultProfileForIdentity(identity));
  const [activity, setActivity] = useState<ActivityMap>({});
  const restoredActivityStorageKey = useRef<string | null>(null);

  useEffect(() => {
    if (!hydrated) return;
    let cancelled = false;
    queueMicrotask(() => {
      if (cancelled) return;
      const identityDefault = defaultProfileForIdentity(identity);
      const savedProfile = window.localStorage.getItem(profileStorageKey);
      const savedActivity = window.localStorage.getItem(activityStorageKey);
      try {
        setProfile(savedProfile
          ? { ...identityDefault, ...JSON.parse(savedProfile) as FusionProfile }
          : identityDefault);
      } catch {
        window.localStorage.removeItem(profileStorageKey);
        setProfile(identityDefault);
      }
      try {
        restoredActivityStorageKey.current = activityStorageKey;
        setActivity(savedActivity ? JSON.parse(savedActivity) as ActivityMap : {});
      } catch {
        window.localStorage.removeItem(activityStorageKey);
        restoredActivityStorageKey.current = activityStorageKey;
        setActivity({});
      }
    });
    return () => {
      cancelled = true;
    };
  }, [activityStorageKey, hydrated, identity, profileStorageKey]);

  useEffect(() => {
    if (!hydrated || restoredActivityStorageKey.current !== activityStorageKey) return;
    window.localStorage.setItem(activityStorageKey, JSON.stringify(activity));
  }, [activity, activityStorageKey, hydrated]);

  const saveProfile = useCallback((nextProfile: FusionProfile) => {
    setProfile(nextProfile);
    window.localStorage.setItem(profileStorageKey, JSON.stringify(nextProfile));
  }, [profileStorageKey]);

  const recordActivityEvent = useCallback((amount = 1) => {
    setActivity((current) => recordActivity(current, amount));
  }, []);

  return {
    profile,
    activity,
    saveProfile,
    recordActivity: recordActivityEvent,
  };
}
