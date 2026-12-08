import { Check, KeyRound, LogIn, Server } from "lucide-react";
import { WEB_SUBSCRIPTION_RUNTIME_AVAILABLE } from "@/lib/web-companion-copy";
import type {
  ProviderKind,
  ProviderPreference,
  SubscriptionRuntime,
} from "@/lib/provider-config";

interface ProviderOption {
  mode: "server" | ProviderKind | SubscriptionRuntime;
  title: string;
  detail: string;
}

const PROVIDER_OPTIONS: ProviderOption[] = [
  {
    mode: "server",
    title: "Deployment default",
    detail: "Use provider settings supplied to the Fusion container.",
  },
  {
    mode: "codex-subscription",
    title: "ChatGPT subscription",
    detail: "Sign in through the official Codex client and use your ChatGPT plan.",
  },
  {
    mode: "claude-subscription",
    title: "Claude subscription",
    detail: "Sign in through Claude Code with a supported Claude plan.",
  },
  {
    mode: "ollama",
    title: "External Ollama",
    detail: "Connect to Ollama running on another node or machine.",
  },
  {
    mode: "llamacpp",
    title: "llama.cpp",
    detail: "Use llama-server's OpenAI-compatible endpoint.",
  },
  {
    mode: "litellm",
    title: "LiteLLM gateway",
    detail: "Connect to a LiteLLM proxy and use any model it exposes.",
  },
  {
    mode: "openai",
    title: "OpenAI",
    detail: "Use an OpenAI model with your API key.",
  },
  {
    mode: "openrouter",
    title: "OpenRouter",
    detail: "Access hosted public models through OpenRouter.",
  },
  {
    mode: "custom",
    title: "Custom compatible API",
    detail: "Groq, Together, vLLM, LM Studio, or another /v1 API.",
  },
];

export interface ProviderOptionListProps {
  codeWorkspaceEnabled: boolean;
  activeMode: ProviderPreference["mode"];
  onSelect: (mode: ProviderPreference["mode"]) => void;
}

export function ProviderOptionList({ codeWorkspaceEnabled, activeMode, onSelect }: ProviderOptionListProps) {
  return (
    <nav className="provider-options" aria-label="Provider type">
      {PROVIDER_OPTIONS.filter((option) => (codeWorkspaceEnabled && WEB_SUBSCRIPTION_RUNTIME_AVAILABLE) || !option.mode.endsWith("-subscription")).map((option) => (
        <button
          type="button"
          key={option.mode}
          className={activeMode === option.mode ? "active" : ""}
          aria-current={activeMode === option.mode ? "true" : undefined}
          onClick={() => onSelect(option.mode)}
        >
          <span className="provider-option-icon" aria-hidden="true">
            {option.mode === "server" ? (
              <Server size={16} />
            ) : option.mode.endsWith("-subscription") ? (
              <LogIn size={16} />
            ) : (
              <KeyRound size={16} />
            )}
          </span>
          <span><strong>{option.title}</strong><small>{option.detail}</small></span>
          {activeMode === option.mode && <Check size={15} aria-hidden="true" />}
        </button>
      ))}
    </nav>
  );
}
