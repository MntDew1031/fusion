"use client";

import { useEffect } from "react";
import { installProductionTelemetryFlush } from "@/lib/production-telemetry-client";

export function ProductionTelemetryBridge() {
  useEffect(() => installProductionTelemetryFlush(), []);
  return null;
}
