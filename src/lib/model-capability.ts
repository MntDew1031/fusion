import { z } from "zod";
import type { ProviderConfig, SubscriptionRuntime } from "@/lib/provider-config";

export const modelCapabilityProfileSchema = z.object({
  id: z.enum(["compact", "standard", "advanced"]),
  label: z.string().min(1).max(80),
  maxSteps: z.number().int().min(4).max(16),
  contextFiles: z.number().int().min(3).max(12),
  verificationCommands: z.number().int().min(1).max(5),
  verificationRetries: z.number().int().min(0).max(2),
  multiFile: z.boolean(),
  strategy: z.string().min(1).max(400),
});

export type ModelCapabilityProfile = z.infer<typeof modelCapabilityProfileSchema>;

const PROFILES = {
  compact: modelCapabilityProfileSchema.parse({
    id: "compact",
    label: "Compact local model",
    maxSteps: 7,
    contextFiles: 6,
    verificationCommands: 1,
    verificationRetries: 0,
    multiFile: false,
    strategy: "Answer greetings, response probes, and questions that need no workspace evidence directly without tools. Never print tool-call syntax. For coding work, handle one file at a time, read only focused paths, use one mutation per turn, and suggest one highest-value check. Ask the user to split broad multi-file work into explicit stages.",
  }),
  standard: modelCapabilityProfileSchema.parse({
    id: "standard",
    label: "Standard coding model",
    maxSteps: 10,
    contextFiles: 9,
    verificationCommands: 3,
    verificationRetries: 1,
    multiFile: true,
    strategy: "Use focused repository context, stage coherent multi-file work atomically, and run the smallest relevant verification plan.",
  }),
  advanced: modelCapabilityProfileSchema.parse({
    id: "advanced",
    label: "Advanced coding runtime",
    maxSteps: 12,
    contextFiles: 12,
    verificationCommands: 5,
    verificationRetries: 2,
    multiFile: true,
    strategy: "Handle complex repository work with bounded context expansion, atomic bundles, and complete verification evidence while keeping tool calls deliberate.",
  }),
} as const satisfies Record<string, ModelCapabilityProfile>;

function parameterBillions(modelId: string) {
  const matches = [...modelId.toLowerCase().matchAll(/(?:^|[^\d.])(\d+(?:\.\d+)?)\s*b(?:[^a-z]|$)/g)];
  return matches.length > 0 ? Number(matches.at(-1)?.[1]) : null;
}

export function resolveModelCapability(options: {
  modelId: string;
  providerConfig?: ProviderConfig;
  subscriptionRuntime?: SubscriptionRuntime;
}) {
  if (options.subscriptionRuntime) return PROFILES.advanced;
  const parameters = parameterBillions(options.modelId);
  if (parameters !== null && parameters <= 9) return PROFILES.compact;
  if (/\bllama[-_. ]?3\.2(?:\b|:)/i.test(options.modelId)) return PROFILES.compact;
  if (parameters !== null && parameters >= 20) return PROFILES.advanced;
  if (/\b(nano|small|mini|flash|haiku)\b/i.test(options.modelId)) return PROFILES.standard;
  if (/\b(codex|opus|sonnet|gpt-5|gpt-4\.1)\b/i.test(options.modelId)) return PROFILES.advanced;
  return PROFILES.standard;
}

export function formatModelCapability(profile: ModelCapabilityProfile) {
  return `Model capability profile: ${profile.label} (${profile.id}). ${profile.strategy} Limits: ${profile.contextFiles} focused files, ${profile.maxSteps} agent steps, ${profile.verificationCommands} verification command${profile.verificationCommands === 1 ? "" : "s"}, ${profile.verificationRetries} verification retr${profile.verificationRetries === 1 ? "y" : "ies"}.`;
}
