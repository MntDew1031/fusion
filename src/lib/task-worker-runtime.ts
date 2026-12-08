import "server-only";

import { z } from "zod";
import type { DevContainerTarget } from "@/lib/preview-runtime";

/**
 * Governed namespace-scoped task-worker admission (0.15 deliverable).
 *
 * Fusion never executes a Dev Container itself. It builds a hardened
 * Kubernetes Job spec and hands it to a controller that holds authority over
 * exactly one namespace. Fusion's own pod keeps no Docker or containerd socket
 * and no broad service-account authority — that boundary is the whole point,
 * so this module deliberately cannot express a privileged workload.
 *
 * Admission is fail-closed at every layer: disabled by default, an unknown
 * runtime kind is refused, and any inspected target carrying a blocked feature
 * is rejected before a spec is ever produced.
 */

export class TaskWorkerAdmissionError extends Error {
  readonly reason: string;
  constructor(reason: string) {
    super(reason);
    this.reason = reason;
  }
}

export const taskWorkerRuntimeKindSchema = z.enum(["none", "kubernetes-job"]);
export type TaskWorkerRuntimeKind = z.infer<typeof taskWorkerRuntimeKindSchema>;

/** Hard ceilings an operator cannot raise from a workspace. */
const MAX_ACTIVE_SECONDS = 3_600;
const DEFAULT_ACTIVE_SECONDS = 900;

function boundedInteger(name: string, fallback: number, minimum: number, maximum: number, environment: NodeJS.ProcessEnv) {
  const value = environment[name]?.trim() ?? "";
  return /^\d+$/.test(value) ? Math.max(minimum, Math.min(maximum, Number(value))) : fallback;
}

export function taskWorkerRuntimeStatus(environment: NodeJS.ProcessEnv = process.env) {
  const enabled = environment.FUSION_DEVCONTAINER_RUNTIME_ENABLED === "true";
  const parsed = taskWorkerRuntimeKindSchema.safeParse(environment.FUSION_DEVCONTAINER_RUNTIME_KIND ?? "none");
  const kind: TaskWorkerRuntimeKind = parsed.success ? parsed.data : "none";
  const namespace = environment.FUSION_TASK_WORKER_NAMESPACE?.trim() || "fusion-task-workers";
  const images = (environment.FUSION_DEVCONTAINER_IMAGE_ALLOWLIST ?? "")
    .split(",")
    .map((entry) => entry.trim())
    .filter(Boolean);
  return {
    // Enabled means "an operator turned it on AND named a governed runtime".
    available: enabled && kind !== "none" && images.length > 0,
    enabled,
    kind,
    namespace,
    allowedImages: images,
    activeDeadlineSeconds: boundedInteger("FUSION_TASK_WORKER_MAX_SECONDS", DEFAULT_ACTIVE_SECONDS, 60, MAX_ACTIVE_SECONDS, environment),
  };
}

/**
 * Images must match an operator entry exactly, including tag or digest. A
 * floating tag would let the contents of an admitted image change underneath
 * the admission decision.
 */
function imageAdmitted(image: string, allowed: readonly string[]) {
  return allowed.includes(image);
}

export interface TaskWorkerRequest {
  readonly ownerId: string;
  readonly workspaceKey: string;
  readonly target: DevContainerTarget;
}

/**
 * Decides whether a target may run, and why not when it may not. Returns a
 * reason rather than throwing so callers can surface it without a try/catch,
 * matching how the preview surface already reports execution state.
 */
export function admitTaskWorker(
  request: TaskWorkerRequest,
  environment: NodeJS.ProcessEnv = process.env,
): { admitted: false; reason: string } | { admitted: true; reason: null } {
  const status = taskWorkerRuntimeStatus(environment);

  if (!status.enabled) return { admitted: false, reason: "An operator has not enabled a governed task-worker runtime." };
  if (status.kind === "none") return { admitted: false, reason: "No governed task-worker runtime is configured." };
  if (status.allowedImages.length === 0) {
    return { admitted: false, reason: "No Dev Container images are allowlisted by the operator." };
  }

  const { target } = request;
  if (!target.configured) return { admitted: false, reason: "This workspace has no Dev Container configuration." };
  if (target.blockedFeatures.length > 0) {
    return { admitted: false, reason: `This Dev Container requests unsupported settings: ${target.blockedFeatures.join(", ")}.` };
  }
  // Building an image needs a builder with authority Fusion deliberately lacks.
  if (target.build) {
    return { admitted: false, reason: "Dev Container builds are not supported; reference a prebuilt allowlisted image." };
  }
  if (!target.image) return { admitted: false, reason: "This Dev Container does not reference an image." };
  if (!imageAdmitted(target.image, status.allowedImages)) {
    return { admitted: false, reason: `Image ${target.image} is not allowlisted by the operator.` };
  }
  // postCreateCommand is arbitrary operator-unreviewed code; it is inspected and
  // reported, never executed.
  return { admitted: true, reason: null };
}

function workerName(ownerId: string, workspaceKey: string) {
  const safe = `${ownerId}-${workspaceKey}`.toLowerCase().replace(/[^a-z0-9-]/g, "-").replace(/-+/g, "-").slice(0, 40).replace(/^-|-$/g, "");
  return `fusion-task-${safe || "worker"}`;
}

/**
 * Builds the hardened Job spec. Every field here is a deliberate restriction,
 * and the accompanying regression asserts each one — a future edit that relaxes
 * the security context fails the suite rather than quietly widening what a
 * workspace can do to the cluster.
 */
export function buildTaskWorkerJob(request: TaskWorkerRequest, environment: NodeJS.ProcessEnv = process.env) {
  const admission = admitTaskWorker(request, environment);
  if (!admission.admitted) throw new TaskWorkerAdmissionError(admission.reason);

  const status = taskWorkerRuntimeStatus(environment);
  const name = workerName(request.ownerId, request.workspaceKey);

  return {
    apiVersion: "batch/v1",
    kind: "Job",
    metadata: {
      name,
      namespace: status.namespace,
      labels: {
        "app.kubernetes.io/name": "fusion-task-worker",
        "app.kubernetes.io/part-of": "fusion",
      },
    },
    spec: {
      backoffLimit: 0,
      activeDeadlineSeconds: status.activeDeadlineSeconds,
      ttlSecondsAfterFinished: 300,
      template: {
        metadata: { labels: { "app.kubernetes.io/name": "fusion-task-worker" } },
        spec: {
          restartPolicy: "Never",
          // The worker needs no API access, so it is given none.
          automountServiceAccountToken: false,
          serviceAccountName: "fusion-task-worker",
          hostNetwork: false,
          hostPID: false,
          hostIPC: false,
          securityContext: {
            runAsNonRoot: true,
            runAsUser: 1001,
            runAsGroup: 1001,
            fsGroup: 1001,
            seccompProfile: { type: "RuntimeDefault" },
          },
          containers: [
            {
              name: "task-worker",
              image: request.target.image,
              imagePullPolicy: "IfNotPresent",
              workingDir: request.target.workspaceFolder ?? "/workspace",
              securityContext: {
                allowPrivilegeEscalation: false,
                privileged: false,
                readOnlyRootFilesystem: true,
                runAsNonRoot: true,
                capabilities: { drop: ["ALL"] },
              },
              resources: {
                requests: { cpu: "100m", memory: "256Mi" },
                limits: { cpu: "2", memory: "2Gi" },
              },
              // Writable scratch without a writable root filesystem.
              volumeMounts: [{ name: "scratch", mountPath: "/tmp" }],
            },
          ],
          volumes: [{ name: "scratch", emptyDir: { medium: "Memory", sizeLimit: "256Mi" } }],
        },
      },
    },
  };
}
