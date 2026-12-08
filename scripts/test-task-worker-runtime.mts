import assert from "node:assert/strict";

/**
 * Governed task-worker admission and spec hardening (0.15).
 *
 * The security-critical assertions are the negative ones: this suite exists to
 * fail if a future edit relaxes the security context or widens what a workspace
 * can ask the cluster to run.
 */

process.env.FUSION_CONNECTION_SECRET = "fusion-task-worker-secret-at-least-32-characters";

const { TaskWorkerAdmissionError, admitTaskWorker, buildTaskWorkerJob, taskWorkerRuntimeStatus } = await import(
  "../src/lib/task-worker-runtime"
);

type Target = Parameters<typeof admitTaskWorker>[0]["target"];

const cleanTarget: Target = {
  configured: true,
  configurationPath: ".devcontainer/devcontainer.json",
  name: "Fusion workspace",
  image: "ghcr.io/example/devcontainer:1.2.3",
  build: null,
  workspaceFolder: "/workspace",
  forwardPorts: [3000],
  postCreateCommand: "npm install",
  blockedFeatures: [],
  execution: "operator-runtime-required",
};

const request = { ownerId: "fusion-owner-1", workspaceKey: "server-mounted", target: cleanTarget };
const governed = {
  ...process.env,
  FUSION_DEVCONTAINER_RUNTIME_ENABLED: "true",
  FUSION_DEVCONTAINER_RUNTIME_KIND: "kubernetes-job",
  FUSION_DEVCONTAINER_IMAGE_ALLOWLIST: "ghcr.io/example/devcontainer:1.2.3",
  FUSION_TASK_WORKER_NAMESPACE: "fusion-task-workers",
} as NodeJS.ProcessEnv;

// Fail closed by default: an unconfigured deployment runs nothing.
const bare = { ...process.env } as NodeJS.ProcessEnv;
delete bare.FUSION_DEVCONTAINER_RUNTIME_ENABLED;
delete bare.FUSION_DEVCONTAINER_RUNTIME_KIND;
delete bare.FUSION_DEVCONTAINER_IMAGE_ALLOWLIST;
assert.equal(taskWorkerRuntimeStatus(bare).available, false);
assert.match(admitTaskWorker(request, bare).reason ?? "", /has not enabled/);

// Enabled without a governed kind is still refused.
assert.match(
  admitTaskWorker(request, { ...bare, FUSION_DEVCONTAINER_RUNTIME_ENABLED: "true" }).reason ?? "",
  /No governed task-worker runtime/,
);

// An unknown runtime kind falls back to none rather than being trusted.
assert.equal(
  taskWorkerRuntimeStatus({ ...governed, FUSION_DEVCONTAINER_RUNTIME_KIND: "docker-socket" } as NodeJS.ProcessEnv).kind,
  "none",
  "an unrecognized runtime kind must not be honored",
);

// Enabled with no allowlisted image runs nothing.
assert.match(
  admitTaskWorker(request, { ...governed, FUSION_DEVCONTAINER_IMAGE_ALLOWLIST: "" } as NodeJS.ProcessEnv).reason ?? "",
  /No Dev Container images are allowlisted/,
);

// The happy path admits.
assert.deepEqual(admitTaskWorker(request, governed), { admitted: true, reason: null });

// Every blocked feature refuses admission, individually.
for (const feature of ["features", "mounts", "runArgs", "privileged", "capAdd", "securityOpt", "hostRequirements"]) {
  const blocked = { ...request, target: { ...cleanTarget, blockedFeatures: [feature] } };
  const decision = admitTaskWorker(blocked, governed);
  assert.equal(decision.admitted, false, `${feature} must refuse admission`);
  assert.match(decision.reason ?? "", new RegExp(feature));
}

// Builds are refused: building needs authority Fusion deliberately lacks.
assert.match(
  admitTaskWorker({ ...request, target: { ...cleanTarget, build: { dockerfile: "Dockerfile", context: "." } } }, governed).reason ?? "",
  /builds are not supported/,
);

// An image outside the allowlist is refused, including a same-repo different tag.
for (const image of ["ghcr.io/example/devcontainer:latest", "ghcr.io/evil/devcontainer:1.2.3", "ghcr.io/example/devcontainer"]) {
  assert.match(
    admitTaskWorker({ ...request, target: { ...cleanTarget, image } }, governed).reason ?? "",
    /not allowlisted/,
    `${image} must not be admitted by a pinned allowlist`,
  );
}

// Building a spec for an inadmissible target throws rather than producing one.
assert.throws(
  () => buildTaskWorkerJob({ ...request, target: { ...cleanTarget, blockedFeatures: ["privileged"] } }, governed),
  (error: unknown) => error instanceof TaskWorkerAdmissionError,
);

// The generated spec must be hardened. These are the assertions that matter.
const job = buildTaskWorkerJob(request, governed);
const pod = job.spec.template.spec;
const container = pod.containers[0];

assert.equal(job.metadata.namespace, "fusion-task-workers", "workers run only in the governed namespace");
assert.equal(job.spec.backoffLimit, 0, "a failed worker must not silently retry");
assert.ok(job.spec.activeDeadlineSeconds > 0 && job.spec.activeDeadlineSeconds <= 3600, "workers must be time-bounded");

assert.equal(pod.automountServiceAccountToken, false, "a worker must receive no API credential");
assert.equal(pod.hostNetwork, false);
assert.equal(pod.hostPID, false);
assert.equal(pod.hostIPC, false);
assert.equal(pod.securityContext.runAsNonRoot, true);
assert.equal(pod.securityContext.seccompProfile.type, "RuntimeDefault");

assert.equal(container.securityContext.privileged, false);
assert.equal(container.securityContext.allowPrivilegeEscalation, false);
assert.equal(container.securityContext.readOnlyRootFilesystem, true);
assert.deepEqual(container.securityContext.capabilities.drop, ["ALL"]);
assert.ok(container.resources.limits.cpu && container.resources.limits.memory, "workers must be resource-capped");
assert.equal(container.image, cleanTarget.image, "only the admitted image is used");

// The spec must not be able to reach the host. Serializing and scanning catches
// a nested reintroduction that a field-by-field check would miss.
const serialized = JSON.stringify(job);
for (const forbidden of ["hostPath", "hostNetwork\":true", "privileged\":true", "docker.sock", "containerd.sock", "/var/run"]) {
  assert.equal(serialized.includes(forbidden), false, `the generated spec must never contain ${forbidden}`);
}

// postCreateCommand is inspected but never executed, so it must not reach the
// container as a command or argument.
assert.equal("command" in container, false, "postCreateCommand must not become a container command");
assert.equal("args" in container, false, "postCreateCommand must not become container args");
assert.equal(serialized.includes("npm install"), false, "the inspected postCreateCommand must not enter the spec");

// Names are sanitized into valid Kubernetes object names.
const messy = buildTaskWorkerJob(
  { ...request, ownerId: "Fusion/Owner_ID!!", workspaceKey: "server-ssh-38C339E6::weird" },
  governed,
);
assert.match(messy.metadata.name, /^[a-z0-9]([-a-z0-9]*[a-z0-9])?$/, "generated names must be RFC 1123 compliant");
assert.ok(messy.metadata.name.length <= 63);

delete process.env.FUSION_CONNECTION_SECRET;
console.log("Fusion governed task-worker admission and hardening regression passed.");
