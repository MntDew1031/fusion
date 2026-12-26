import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { test } from "node:test";

const { Mastra } = await import("@mastra/core/mastra");
const commonJS = createRequire(import.meta.url)("@mastra/core/mastra");
const community = await import("@mastra/core/fusion-community");
const refusal = { code: "FUSION_MASTRA_ENTERPRISE_UNAVAILABLE" };

test("community Core initializes in ESM and CommonJS", () => {
  for (const Core of [Mastra, commonJS.Mastra]) {
    const instance = new Core({ server: {} });
    assert.equal(instance.getServer().fga, undefined);
    instance.setServer({});
    assert.equal(instance.getServer().fga, undefined);
  }
});

test("Mastra refuses a configured FGA provider at construction and update", () => {
  const provider = {};
  for (const Core of [Mastra, commonJS.Mastra]) {
    assert.throws(() => new Core({ server: { fga: provider } }), refusal);
    const instance = new Core({ server: {} });
    assert.throws(() => instance.setServer({ fga: provider }), refusal);
    assert.equal(instance.getServer().fga, undefined);
    instance.getServer().fga = provider;
    assert.throws(() => instance.getServer(), refusal);
  }
});

test("Mastra refuses Studio FGA configuration and later mutation", () => {
  const provider = {};
  for (const Core of [Mastra, commonJS.Mastra]) {
    assert.throws(() => new Core({ studio: { fga: provider } }), refusal);
    const instance = new Core({ studio: {} });
    assert.throws(() => instance.setStudio({ fga: provider }), refusal);
    assert.equal(instance.getStudio().fga, undefined);
    instance.getStudio().fga = provider;
    assert.throws(() => instance.getStudio(), refusal);
  }
});

test("Mastra refuses each enterprise key setting without exposing its value", () => {
  const placeholder = "synthetic";
  const rejects = (error) => error.code === refusal.code && !error.message.includes(placeholder);
  for (const variable of ["MASTRA_LICENSE_KEY", "MASTRA_EE_LICENSE", "MASTRA_EE_LICENSE_KEY"]) {
    const previous = process.env[variable];
    process.env[variable] = placeholder;
    try {
      for (const Core of [Mastra, commonJS.Mastra]) {
        assert.throws(() => new Core({}), rejects);
      }
    } finally {
      if (previous === undefined) delete process.env[variable];
      else process.env[variable] = previous;
    }
  }
  assert.throws(() => new Mastra({ licenseKey: placeholder }), rejects);
});

test("the community boundary refuses every linked FGA operation", () => {
  for (const action of [
    community.requireFGA,
    community.getAgentFGAResourceId,
    community.getAgentToolFGAResourceId,
    community.getMCPToolFGAResourceId,
    community.getStandaloneToolFGAResourceId,
    community.getWorkflowFGAResourceId,
  ]) {
    assert.throws(() => action({}), refusal);
  }
});
