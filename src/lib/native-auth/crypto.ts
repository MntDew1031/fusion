import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
export function randomOpaque() { return randomBytes(32).toString("base64url"); }
export function sha256(value: string) { return createHash("sha256").update(value).digest("hex"); }
export function challengeFor(verifier: string) { return createHash("sha256").update(verifier).digest("base64url"); }
export function equalSecret(a: string, b: string) { const first = Buffer.from(a); const second = Buffer.from(b); return first.length === second.length && timingSafeEqual(first, second); }
export function nativeOwnerId(userId: string) { return `fusion-${sha256(userId).slice(0, 32)}`; }
