"use strict";

function refuseEnterpriseConfiguration() {
  const error = new Error("This Fusion build does not support Mastra enterprise authorization or licensing.");
  error.code = "FUSION_MASTRA_ENTERPRISE_UNAVAILABLE";
  throw error;
}

function assertCommunityConfiguration({ fga, studioFga, licenseKey } = {}) {
  const env = typeof process === "undefined" ? {} : process.env;
  if (fga != null || studioFga != null || licenseKey != null ||
      env.MASTRA_LICENSE_KEY || env.MASTRA_EE_LICENSE || env.MASTRA_EE_LICENSE_KEY) {
    refuseEnterpriseConfiguration();
  }
}

// These names are referenced by the community callers before their provider checks.
// They never grant a permission here.
exports.MastraFGAPermissions = Object.freeze({
  AGENT_CONTROLLER_EXECUTE: "agent-controller:execute",
  AGENT_CONTROLLER_READ: "agent-controller:read",
  AGENTS_EXECUTE: "agents:execute",
  MEMORY_READ: "memory:read",
  MEMORY_WRITE: "memory:write",
  TOOLS_EXECUTE: "tools:execute",
  WORKFLOWS_EXECUTE: "workflows:execute",
});

exports.assertCommunityConfiguration = assertCommunityConfiguration;
exports.requireFGA = refuseEnterpriseConfiguration;
exports.getAgentFGAResourceId = refuseEnterpriseConfiguration;
exports.getAgentToolFGAResourceId = refuseEnterpriseConfiguration;
exports.getMCPToolFGAResourceId = refuseEnterpriseConfiguration;
exports.getStandaloneToolFGAResourceId = refuseEnterpriseConfiguration;
exports.getWorkflowFGAResourceId = refuseEnterpriseConfiguration;
exports.FGADeniedError = class FGADeniedError extends Error {
  constructor() {
    super("Mastra enterprise authorization is unavailable in this Fusion build.");
    this.code = "FUSION_MASTRA_ENTERPRISE_UNAVAILABLE";
  }
};

assertCommunityConfiguration();
