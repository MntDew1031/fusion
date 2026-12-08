import { handleNativeRequest } from "@/lib/native-auth/runtime";
export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export const maxDuration = 20;
export async function POST(request: Request) { return handleNativeRequest(request, "api"); }
