import { NextResponse } from "next/server";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { ModelBudgetError, readModelBudget, writeModelBudget } from "@/lib/model-budget";
import { recordGovernanceAudit } from "@/lib/governance-audit";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
async function owner() { if (!(await serverWorkspaceAccessAllowed())) throw new ModelBudgetError("Model budget access is not authorized.", 403); return getServerResourceId(); }
function failure(error: unknown) { return NextResponse.json({ error: error instanceof Error ? error.message : "Model budget request failed." }, { status: error instanceof ModelBudgetError ? error.status : 400 }); }
export async function GET() { try { return NextResponse.json(await readModelBudget(await owner()), { headers: { "Cache-Control": "no-store" } }); } catch (error) { return failure(error); } }
export async function PATCH(request: Request) { let body: unknown; try { body = await readBoundedJson(request, 8_000); } catch (error) { return safetyErrorResponse(error) ?? failure(error); } try { const ownerId = await owner(); const result = await writeModelBudget(ownerId, body); await recordGovernanceAudit(ownerId, { category: "policy", action: "model-budget-update", target: "model-budget", workspaceKey: null, outcome: "success", detail: `${result.policy.monthlyRequestLimit} requests ${result.policy.monthlyEstimatedInputTokens} input units` }); return NextResponse.json(result); } catch (error) { return failure(error); } }
