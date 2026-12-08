import "server-only";
import { z } from "zod";
export const fusionRoleSchema = z.enum(["admin", "member", "viewer"]);
export type FusionPrincipal = { ownerId: string; organizationId: string | null; role: z.infer<typeof fusionRoleSchema>; roles: string[]; permissions: string[] };
function normalizeRole(role: string | undefined, roles: string[] | undefined) { const candidates = [role, ...(roles ?? [])].filter(Boolean).map((value) => String(value).toLowerCase()); if (candidates.some((value) => /admin|owner/.test(value))) return "admin" as const; if (candidates.some((value) => /viewer|read/.test(value))) return "viewer" as const; return "member" as const; }
export function principalFromAuth(input: { ownerId: string; organizationId?: string; role?: string; roles?: string[]; permissions?: string[] }): FusionPrincipal { return { ownerId: input.ownerId, organizationId: input.organizationId ?? null, role: normalizeRole(input.role, input.roles), roles: input.roles ?? (input.role ? [input.role] : []), permissions: input.permissions ?? [] }; }
export function requireFusionRole(principal: FusionPrincipal, allowed: Array<FusionPrincipal["role"]>) { if (!allowed.includes(principal.role)) throw new Error(`This action requires ${allowed.join(" or ")} role.`); return principal; }
export function canMutateWorkspace(principal: FusionPrincipal) { return principal.role === "admin" || principal.role === "member"; }
export function canManageGovernance(principal: FusionPrincipal) { return principal.role === "admin"; }
export function organizationScopeKey(principal: FusionPrincipal) { return principal.organizationId ? `org-${principal.organizationId}` : principal.ownerId; }
