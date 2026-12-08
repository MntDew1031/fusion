"use client";

import { useCallback, useEffect, useMemo, useState } from "react";

import {
  agentAccessModeSchema,
  capAgentAccessMode,
  DEFAULT_USER_TOOL_POLICY,
  maximumToolPolicy,
  userToolPolicySchema,
  type AgentAccessMode,
  type UserToolPolicy,
} from "@/lib/agent-access";

type ToolPolicyPayload = {
  policy: UserToolPolicy;
  maximumAccess: AgentAccessMode;
  maximumPolicy: UserToolPolicy;
};

export interface AgentPolicyControllerOptions {
  hydrated: boolean;
  maximumAccess: AgentAccessMode;
  accessModeStorageKey: string;
}

export interface AgentPolicyController {
  accessMode: AgentAccessMode;
  setAccessMode: (mode: AgentAccessMode) => void;
  policy: UserToolPolicy;
  maximumPolicy: UserToolPolicy;
  approveForMeSummary: string;
  savePolicy: (policy: UserToolPolicy) => Promise<void>;
}

function parsePolicyPayload(payload: ToolPolicyPayload) {
  return {
    policy: userToolPolicySchema.parse(payload.policy),
    maximumPolicy: userToolPolicySchema.parse(payload.maximumPolicy),
  };
}

export function useAgentPolicyController({
  hydrated,
  maximumAccess,
  accessModeStorageKey,
}: AgentPolicyControllerOptions): AgentPolicyController {
  const [requestedAccessMode, setRequestedAccessMode] = useState<AgentAccessMode>("ask");
  const [policy, setPolicy] = useState<UserToolPolicy>(DEFAULT_USER_TOOL_POLICY);
  const [maximumPolicy, setMaximumPolicy] = useState<UserToolPolicy>(() =>
    maximumToolPolicy("full-access"),
  );

  const setAccessMode = useCallback((mode: AgentAccessMode) => {
    setRequestedAccessMode(capAgentAccessMode(mode, maximumAccess));
  }, [maximumAccess]);

  useEffect(() => {
    if (!hydrated) return;
    let cancelled = false;
    queueMicrotask(() => {
      if (cancelled) return;
      const stored = agentAccessModeSchema.safeParse(
        window.sessionStorage.getItem(accessModeStorageKey),
      );
      if (stored.success) setRequestedAccessMode(stored.data);
    });
    return () => {
      cancelled = true;
    };
  }, [accessModeStorageKey, hydrated]);

  const accessMode = capAgentAccessMode(requestedAccessMode, maximumAccess);

  useEffect(() => {
    if (!hydrated) return;
    window.sessionStorage.setItem(accessModeStorageKey, accessMode);
  }, [accessMode, accessModeStorageKey, hydrated]);

  useEffect(() => {
    if (!hydrated) return;
    let cancelled = false;
    void fetch("/api/agent-policy", { cache: "no-store" })
      .then(async (response) => {
        const payload = await response.json() as ToolPolicyPayload & { error?: string };
        if (!response.ok) throw new Error(payload.error ?? "Agent policy could not be loaded.");
        return parsePolicyPayload(payload);
      })
      .then((next) => {
        if (cancelled) return;
        setPolicy(next.policy);
        setMaximumPolicy(next.maximumPolicy);
      })
      .catch(() => undefined);
    return () => {
      cancelled = true;
    };
  }, [hydrated]);

  const savePolicy = useCallback(async (nextPolicy: UserToolPolicy) => {
    const response = await fetch("/api/agent-policy", {
      method: "PUT",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(nextPolicy),
    });
    const payload = await response.json() as ToolPolicyPayload & { error?: string };
    if (!response.ok) throw new Error(payload.error ?? "Agent policy could not be saved.");
    const next = parsePolicyPayload(payload);
    setPolicy(next.policy);
    setMaximumPolicy(next.maximumPolicy);
  }, []);

  const approveForMeSummary = useMemo(() => [
    policy.fileEdits === "allow" ? "edits allowed" : "edits ask",
    policy.verification === "allow" ? "checks allowed" : "checks ask",
    policy.agentCommands === "allow" ? "commands allowed" : "commands ask",
  ].join(" · "), [policy]);

  return {
    accessMode,
    setAccessMode,
    policy,
    maximumPolicy,
    approveForMeSummary,
    savePolicy,
  };
}
