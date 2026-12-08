"use client";

import { SettingsPageFrame } from "@/components/settings-page-frame";

import {
  Eye,
  EyeOff,
  ExternalLink,
  LogIn,
  LogOut,
  LoaderCircle,
  Server,
  ShieldCheck,
} from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { ModelCombobox } from "@/components/model-combobox";
import { ProviderOptionList } from "@/components/provider-option-list";
import type { StatusPayload } from "@/hooks/use-deployment-status-controller";
import { useProviderSettingsContext } from "@/hooks/use-provider-settings-context";
import { sameProviderConnection } from "@/lib/model-status-presentation";
import { MAX_CONTEXT_OVERRIDE, MIN_CONTEXT_OVERRIDE, type ProviderContextOverrideChange } from "@/lib/provider-model";
import type { SubscriptionRuntimeStatus } from "@/lib/subscription-runtime";
import {
  PROVIDER_PRESETS,
  preferenceToProviderConfig,
  preferenceToSubscriptionRuntime,
  type ProviderPreference,
  type SubscriptionReasoningEffort,
  type SubscriptionRuntime,
} from "@/lib/provider-config";
const REASONING_EFFORTS: SubscriptionReasoningEffort[] = ["low", "medium", "high", "xhigh"];
type ConnectionResult = Partial<StatusPayload>;
type LoginSession = {
  id: string;
  runtime: SubscriptionRuntime;
  output: string;
  status: "running" | "complete" | "failed";
  loginUrl?: string;
};
export function ProviderSettings({
  codeWorkspaceEnabled,
  value,
  initialStatus = null,
  onClose,
  onSave,
}: {
  codeWorkspaceEnabled: boolean;
  value: ProviderPreference;
  initialStatus?: StatusPayload | null;
  onClose: () => void;
  onSave: (value: ProviderPreference, override?: ProviderContextOverrideChange) => boolean | void | Promise<boolean | void>;
}) {
  const [draft, setDraft] = useState(value);
  const [showKey, setShowKey] = useState(false);
  const [testing, setTesting] = useState(false);
  const [saving, setSaving] = useState(false);
  const [result, setResult] = useState<ConnectionResult | null>(null);
  const [testedDraft, setTestedDraft] = useState<ProviderPreference | null>(null);
  const [subscriptionStatus, setSubscriptionStatus] = useState<SubscriptionRuntimeStatus | null>(null);
  const [loginSession, setLoginSession] = useState<LoginSession | null>(null);
  const [authorizationCode, setAuthorizationCode] = useState("");
  const authRequestGeneration = useRef(0);
  const selectedSubscriptionRuntime = useRef<SubscriptionRuntime | undefined>(undefined);

  const subscriptionRuntime = preferenceToSubscriptionRuntime(draft);
  const catalogStatus = (testedDraft && sameProviderConnection(testedDraft, draft) ? result : null)
    ?? (sameProviderConnection(draft, value) ? initialStatus : null);
  const context = useProviderSettingsContext(draft, value, catalogStatus);
  const availableModels = subscriptionRuntime ? subscriptionStatus?.models ?? [] : context.options;
  useEffect(() => {
    selectedSubscriptionRuntime.current = subscriptionRuntime;
    authRequestGeneration.current += 1;
    setAuthorizationCode("");
    setLoginSession((current) =>
      current?.runtime === subscriptionRuntime ? current : null,
    );
  }, [subscriptionRuntime]);

  const readSubscriptionStatus = async (runtime: SubscriptionRuntime, announce = false) => {
    setTesting(true);
    setResult(null);
    try {
      const response = await fetch(
        `/api/subscriptions/status?runtime=${encodeURIComponent(runtime)}`,
        { cache: "no-store" },
      );
      const payload = (await response.json()) as SubscriptionRuntimeStatus & { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "Subscription status check failed.");
      setSubscriptionStatus(payload);
      if (announce) {
        setResult({
          online: payload.bridgeEnabled && payload.installed && payload.authenticated,
          modelAvailable: false,
          message: payload.message ?? (payload.authenticated ? "Subscription runtime is ready." : "Subscription runtime needs attention."),
        });
      }
    } catch (error) {
      setSubscriptionStatus({
        runtime,
        bridgeEnabled: false,
        identityMode: "unavailable",
        installed: false,
        authenticated: false,
        message: error instanceof Error ? error.message : "Subscription status check failed.",
      });
      if (announce) setResult({ online: false, modelAvailable: false, message: error instanceof Error ? error.message : "Subscription status check failed." });
    } finally {
      setTesting(false);
    }
  };

  useEffect(() => {
    if (!subscriptionRuntime) return;
    const timeout = window.setTimeout(() => void readSubscriptionStatus(subscriptionRuntime), 0);
    return () => window.clearTimeout(timeout);
  }, [subscriptionRuntime]);

  useEffect(() => {
    if (
      !loginSession ||
      loginSession.status !== "running" ||
      loginSession.runtime !== subscriptionRuntime
    ) return;
    const interval = window.setInterval(() => {
      fetch(`/api/subscriptions/auth?sessionId=${encodeURIComponent(loginSession.id)}`, {
        cache: "no-store",
      })
        .then((response) => response.json())
        .then((payload: LoginSession & { error?: string }) => {
          if (payload.error) throw new Error(payload.error);
          setLoginSession(payload);
          if (payload.status === "complete" && subscriptionRuntime) {
            void readSubscriptionStatus(subscriptionRuntime);
          }
        })
        .catch((error: Error) => {
          setLoginSession((current) =>
            current
              ? { ...current, status: "failed", output: error.message }
              : current,
          );
        });
    }, 1_500);
    return () => window.clearInterval(interval);
  }, [loginSession, subscriptionRuntime]);

  const selectMode = (mode: ProviderPreference["mode"]) => {
    authRequestGeneration.current += 1;
    setResult(null);
    setTestedDraft(null);
    setSubscriptionStatus(null);
    setLoginSession(null);
    if (mode === "server") {
      setDraft((current) => current.mode === "server" ? current : { ...current, mode, modelId: "" });
      return;
    }
    if (mode === "codex-subscription" || mode === "claude-subscription") {
      setDraft((current) => ({
        ...current,
        mode,
        providerId: mode === "codex-subscription" ? "chatgpt" : "claude",
        modelId: mode === "codex-subscription" ? "codex-auto" : "claude-code-auto",
        reasoningEffort: "medium",
        baseUrl: "",
        apiKey: "",
      }));
      return;
    }
    setDraft((current) => ({
      ...current,
      mode,
      ...PROVIDER_PRESETS[mode],
      apiKey: mode === "ollama" || mode === "llamacpp" ? "" : current.apiKey,
    }));
  };

  const testConnection = async () => {
    if (subscriptionRuntime) {
      await readSubscriptionStatus(subscriptionRuntime, true);
      return;
    }
    setTesting(true);
    try {
      const config = preferenceToProviderConfig(draft);
      const params = new URLSearchParams({ refresh: "1" });
      if (!config && draft.modelId) params.set("modelId", draft.modelId);
      const response = await fetch(`/api/status?${params}`, {
        method: config ? "POST" : "GET",
        headers: config ? { "Content-Type": "application/json" } : undefined,
        body: config ? JSON.stringify(config) : undefined,
      });
      const payload = (await response.json()) as ConnectionResult & {
        error?: string;
      };
      if (!response.ok) throw new Error(payload.error ?? "Connection test failed.");
      setResult(payload);
      setTestedDraft(draft);
    } catch (error) {
      setTestedDraft(null);
      setResult({
        online: false,
        modelAvailable: false,
        message: error instanceof Error ? error.message : "Connection test failed.",
      });
    } finally {
      setTesting(false);
    }
  };

  const startSubscriptionSignIn = async () => {
    if (!subscriptionRuntime) return;
    const requestedRuntime = subscriptionRuntime;
    const requestGeneration = ++authRequestGeneration.current;
    setTesting(true);
    setLoginSession(null);
    try {
      const response = await fetch("/api/subscriptions/auth", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "start", runtime: subscriptionRuntime }),
      });
      const payload = (await response.json()) as LoginSession & { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "Sign-in could not start.");
      if (
        authRequestGeneration.current !== requestGeneration ||
        selectedSubscriptionRuntime.current !== requestedRuntime ||
        payload.runtime !== requestedRuntime
      ) return;
      setLoginSession(payload);
    } catch (error) {
      if (
        authRequestGeneration.current !== requestGeneration ||
        selectedSubscriptionRuntime.current !== requestedRuntime
      ) return;
      setLoginSession({
        id: crypto.randomUUID(),
        runtime: requestedRuntime,
        output: error instanceof Error ? error.message : "Sign-in could not start.",
        status: "failed",
      });
    } finally {
      setTesting(false);
    }
  };

  const submitAuthorizationCode = async () => {
    if (!loginSession || !authorizationCode.trim()) return;
    setTesting(true);
    try {
      const response = await fetch("/api/subscriptions/auth", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          action: "answer",
          sessionId: loginSession.id,
          value: authorizationCode,
        }),
      });
      const payload = (await response.json()) as LoginSession & { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "Authorization code was rejected.");
      setLoginSession(payload);
      setAuthorizationCode("");
    } catch (error) {
      setLoginSession((current) =>
        current
          ? {
              ...current,
              output: `${current.output}\n${error instanceof Error ? error.message : "Authorization code was rejected."}`,
            }
          : current,
      );
    } finally {
      setTesting(false);
    }
  };

  const signOutSubscription = async () => {
    if (!subscriptionRuntime) return;
    setTesting(true);
    try {
      const response = await fetch("/api/subscriptions/auth", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "logout", runtime: subscriptionRuntime }),
      });
      if (!response.ok) {
        const payload = (await response.json()) as { error?: string };
        throw new Error(payload.error ?? "Sign-out failed.");
      }
      setLoginSession(null);
      await readSubscriptionStatus(subscriptionRuntime);
    } finally {
      setTesting(false);
    }
  };

  const save = async () => {
    try {
      const config = preferenceToProviderConfig(draft);
      const listUnavailable = result?.statusCode === 404 || result?.statusCode === 405 || result?.statusCode === 501;
      const testedConnection = testedDraft && sameProviderConnection(testedDraft, draft)
        && (result?.online || listUnavailable)
        && (testedDraft.modelId === draft.modelId || result?.models?.includes(draft.modelId));
      if (config && !testedConnection && !sameProviderConnection(draft, value)) {
        setResult({
          online: false,
          modelAvailable: false,
          message: "Test this exact provider configuration successfully before saving it.",
        });
        return;
      }
      if (context.invalid) return;
      setSaving(true);
      if (await onSave(draft, context.change) !== false) onClose();
    } catch (error) {
      setResult({
        online: false,
        message: error instanceof Error ? error.message : "Check the provider fields.",
      });
    } finally {
      setSaving(false);
    }
  };

  return (
    <SettingsPageFrame className="provider-settings">
        <header className="settings-header">
          <div>
            <span className="settings-kicker">Model connection</span>
            <h2 id="provider-settings-title">Provider settings</h2>
          </div>
        </header>

        <div className="settings-body">
          <ProviderOptionList codeWorkspaceEnabled={codeWorkspaceEnabled} activeMode={draft.mode} onSelect={selectMode} />

          <div className="provider-form">
            {draft.mode === "server" ? (
              <div className="server-default-card">
                <Server size={25} />
                <h3>Use the deployment configuration</h3>
                <p>
                  Fusion will use <code>AI_BASE_URL</code>, <code>AI_MODEL</code>,
                  and the optional server-side <code>AI_API_KEY</code>. This is the
                  safest way to keep a shared API key out of the browser.
                </p>
                <ModelCombobox
                  label="Deployment models"
                  value={context.modelId}
                  models={availableModels}
                  loading={testing}
                  selectedDetail={context.detail}
                  offline={catalogStatus?.online === false && catalogStatus.reason !== "busy"}
                  staleSince={catalogStatus?.stale ? catalogStatus.lastUpdated : null}
                  onChange={(modelId) => setDraft({ ...draft, modelId })}
                  onRefresh={() => void testConnection()}
                  helperText="Model discovery uses the deployment endpoint without exposing its server-side API key."
                />
              </div>
            ) : subscriptionRuntime ? (
              <div className="subscription-runtime-card">
                <div className="subscription-runtime-heading">
                  <span className={subscriptionStatus?.authenticated ? "subscription-orbit ready" : "subscription-orbit"}>
                    <LogIn size={22} />
                  </span>
                  <div>
                    <span className="settings-kicker">Official coding runtime</span>
                    <h3>{subscriptionRuntime === "codex-subscription" ? "ChatGPT + Codex" : "Claude + Claude Code"}</h3>
                    <p>
                      Fusion launches the provider&apos;s official client in an isolated copy of your Monaco workspace. Subscription credentials never become Mastra API keys.
                    </p>
                  </div>
                </div>

                {subscriptionStatus && (
                  <div className={`subscription-status ${subscriptionStatus.authenticated ? "ready" : "attention"}`}>
                    <span className="connection-result-dot" />
                    <div>
                      <strong>{subscriptionStatus.authenticated ? "READY" : "SIGN-IN REQUIRED"}</strong>
                      <p>{subscriptionStatus.message}</p>
                      <small>
                        Identity: {subscriptionStatus.identityMode === "workos" ? "isolated WorkOS user" : subscriptionStatus.identityMode === "local-owner" ? "shared local owner" : "not configured"}
                        {subscriptionStatus.accountLabel ? ` · ${subscriptionStatus.accountLabel}` : ""}
                      </small>
                    </div>
                  </div>
                )}

                {subscriptionStatus?.identityMode === "local-owner" && (
                  <div className="subscription-warning">
                    <ShieldCheck size={15} />
                    <span>Local-owner mode shares one provider login with everyone who can reach this Fusion instance. Configure WorkOS before exposing it beyond a trusted single-user network.</span>
                  </div>
                )}

                <div className="subscription-model-config">
                  <ModelCombobox
                    label={subscriptionRuntime === "codex-subscription" ? "Codex model" : "Claude model"}
                    value={draft.modelId}
                    models={availableModels}
                    automatic={{
                      id: subscriptionRuntime === "codex-subscription" ? "codex-auto" : "claude-code-auto",
                      label: "Automatic",
                      detail: "Let the provider choose",
                    }}
                    loading={testing}
                    onChange={(modelId) => setDraft({ ...draft, modelId })}
                    onRefresh={() => void testConnection()}
                    helperText="Search every model advertised by the signed-in provider, or enter an exact model ID."
                  />
                  {subscriptionRuntime === "codex-subscription" && context.model?.supportsReasoning !== false && (
                    <fieldset>
                      <legend>Reasoning effort</legend>
                      <div className="reasoning-options">
                        {REASONING_EFFORTS.map((effort) => (
                          <button
                            type="button"
                            key={effort}
                            aria-pressed={draft.reasoningEffort === effort}
                            className={draft.reasoningEffort === effort ? "active" : ""}
                            onClick={() => setDraft({ ...draft, reasoningEffort: effort })}
                          >
                            {effort}
                          </button>
                        ))}
                      </div>
                      <small>Lower is faster. High and xhigh spend more subscription compute on difficult coding tasks.</small>
                    </fieldset>
                  )}
                </div>

                {subscriptionRuntime === "codex-subscription" && !subscriptionStatus?.authenticated && (
                  <div className="subscription-help">
                    <ShieldCheck size={15} />
                    <div>
                      <strong>HEADLESS LOGIN REQUIREMENT</strong>
                      <p>Codex device authorization is a beta ChatGPT setting. Enable it under Security and login, then start a new sign-in session here.</p>
                      <span>
                        <a href="https://chatgpt.com/#settings/Security" target="_blank" rel="noreferrer">Open ChatGPT Security <ExternalLink size={11} /></a>
                        <a href="https://learn.chatgpt.com/docs/auth#login-on-headless-devices" target="_blank" rel="noreferrer">OpenAI login guide <ExternalLink size={11} /></a>
                      </span>
                    </div>
                  </div>
                )}

                {loginSession?.runtime === subscriptionRuntime && (
                  <div className="subscription-login-console">
                    <header><span>{subscriptionRuntime === "codex-subscription" ? "CODEX AUTH CHANNEL" : "CLAUDE AUTH CHANNEL"}</span><strong>{loginSession.status.toUpperCase()}</strong></header>
                    <pre>{loginSession.output || "Waiting for the provider…"}</pre>
                    {loginSession.loginUrl && (
                      <a href={loginSession.loginUrl} target="_blank" rel="noreferrer">
                        Open secure provider sign-in <ExternalLink size={13} />
                      </a>
                    )}
                    {loginSession.status === "running" && subscriptionRuntime === "claude-subscription" && (
                      <div className="subscription-code-entry">
                        <input
                          value={authorizationCode}
                          onChange={(event) => setAuthorizationCode(event.target.value)}
                          placeholder="Paste the authorization code if requested"
                          autoComplete="off"
                        />
                        <button onClick={submitAuthorizationCode} disabled={!authorizationCode.trim() || testing}>Send code</button>
                      </div>
                    )}
                  </div>
                )}

                <div className="subscription-actions">
                  {subscriptionStatus?.authenticated ? (
                    <button onClick={signOutSubscription} disabled={testing}><LogOut size={14} /> Sign out provider</button>
                  ) : (
                    <button className="primary" onClick={startSubscriptionSignIn} disabled={testing || subscriptionStatus?.installed === false}>
                      {testing ? <LoaderCircle className="spin" size={14} /> : <LogIn size={14} />}
                      Start secure sign-in
                    </button>
                  )}
                </div>
              </div>
            ) : (
              <>
                <label>
                  <span>Base URL</span>
                  <input
                    type="url"
                    inputMode="url"
                    autoCapitalize="none"
                    autoCorrect="off"
                    value={draft.baseUrl}
                    onChange={(event) => setDraft({ ...draft, baseUrl: event.target.value })}
                    placeholder="http://192.0.2.10:8080/v1"
                  />
                  <small>Fusion adds <code>/v1</code> when it is omitted.</small>
                </label>

                <div className="provider-form-row">
                  <label>
                    <span>Provider ID</span>
                    <input
                      autoCapitalize="none"
                      value={draft.providerId}
                      onChange={(event) => setDraft({ ...draft, providerId: event.target.value })}
                    />
                  </label>
                  <ModelCombobox
                    label="Model ID"
                    value={draft.modelId}
                    models={availableModels}
                    loading={testing}
                    selectedDetail={context.detail}
                    offline={catalogStatus?.online === false && catalogStatus.reason !== "busy"}
                    staleSince={catalogStatus?.stale ? catalogStatus.lastUpdated : null}
                    onChange={(modelId) => setDraft({ ...draft, modelId })}
                    onRefresh={() => void testConnection()}
                    helperText="Discover the provider catalog, search it, or enter an exact compatible model ID."
                  />
                </div>

                <label>
                  <span>API key <em>optional only when the endpoint allows anonymous access</em></span>
                  <div className="secret-input">
                    <input
                      type={showKey ? "text" : "password"}
                      autoCapitalize="none"
                      autoComplete="off"
                      value={draft.apiKey}
                      onChange={(event) => setDraft({ ...draft, apiKey: event.target.value })}
                      placeholder="sk-…"
                    />
                    <button type="button" onClick={() => setShowKey((shown) => !shown)} aria-label={showKey ? "Hide API key" : "Show API key"}>
                      {showKey ? <EyeOff size={15} /> : <Eye size={15} />}
                    </button>
                  </div>
                </label>

                <div className="secret-note">
                  <ShieldCheck size={15} />
                  <span>The API key is kept in this browser tab only. A new tab requires it again. Use HTTPS before sending hosted-provider keys over a network.</span>
                </div>
              </>
            )}

            {!subscriptionRuntime && context.canOverride && (
              <label>
                <span>Context size override</span>
                <input
                  type="number"
                  min={MIN_CONTEXT_OVERRIDE}
                  max={MAX_CONTEXT_OVERRIDE}
                  step={1}
                  aria-label="Context size override"
                  value={context.input}
                  aria-invalid={context.invalid || undefined}
                  placeholder="Unknown size"
                  onChange={(event) => context.setInput(event.target.value)}
                />
                <small>{context.invalid
                  ? `Enter ${MIN_CONTEXT_OVERRIDE.toLocaleString()} to ${MAX_CONTEXT_OVERRIDE.toLocaleString()} whole tokens.`
                  : context.input ? "Set by you. Clear this field to remove the override." : "Enter the model's context window in tokens."}</small>
              </label>
            )}

            {result && (
              <div className={`connection-result ${result.online ? "success" : "error"}`}>
                <span className="connection-result-dot" />
                <span>
                  {result.online
                    ? result.modelAvailable
                      ? "Connected and model found."
                      : `${result.message ?? "Endpoint connected; model ID was not listed."}${result.models?.length ? ` Available: ${result.models.slice(0, 5).join(", ")}` : ""}`
                    : !subscriptionRuntime && (result.statusCode === 404 || result.statusCode === 405 || result.statusCode === 501)
                      ? "This endpoint did not provide a model list. Enter the model ID manually."
                      : result.message ?? "Connection failed."}
                </span>
              </div>
            )}
          </div>
        </div>

        <footer className="settings-footer">
          <button className="settings-test" onClick={testConnection} disabled={testing || saving}>
            {testing && <LoaderCircle className="spin" size={14} />}
            Test connection
          </button>
          <span />
          <button className="settings-cancel" onClick={onClose}>Cancel</button>
          <button className="settings-save" onClick={save} disabled={testing || saving || context.invalid}>Save provider</button>
        </footer>
      </SettingsPageFrame>
  );
}
