import type { PromptRecipe } from "@/components/vibe-tools";
import type { EditorFile } from "@/lib/editor-types";

export const DEFAULT_WORKSPACE_FILES: EditorFile[] = [
  {
    path: "src/app.tsx",
    language: "typescript",
    version: 1,
    content: `type WelcomeProps = {
  name: string;
};

export function Welcome({ name }: WelcomeProps) {
  return (
    <main className="welcome">
      <p className="eyebrow">Local-first workspace</p>
      <h1>Hello, {name}.</h1>
      <p>Ask Fusion to inspect this component or build something new.</p>
    </main>
  );
}
`,
  },
  {
    path: "src/styles.css",
    language: "css",
    version: 1,
    content: `.welcome {
  min-height: 100vh;
  display: grid;
  place-content: center;
  padding: 3rem;
  background: #181818;
  color: #f5f5f5;
}

.eyebrow {
  color: #6da7f2;
  text-transform: uppercase;
  letter-spacing: 0.12em;
}
`,
  },
  {
    path: "README.md",
    language: "markdown",
    version: 1,
    content: `# Fusion workspace

This virtual project is shared with the adjacent Mastra coding agent. It can read files and propose approval-gated creations or overwrites.
`,
  },
];

export const WORKSPACE_PROMPT_RECIPES: PromptRecipe[] = [
  {
    id: "ship-page",
    title: "Ship a complete page",
    detail: "Turn the current idea into a responsive, production-minded page.",
    mode: "build",
    task: "build",
    prompt: "Inspect the workspace, then build a complete responsive page from the current project direction. Reuse the existing design language, include polished loading and empty states, and keep the implementation cohesive across every required file.",
  },
  {
    id: "polish-interface",
    title: "Polish the interface",
    detail: "Improve hierarchy, spacing, responsiveness, and interaction feedback.",
    mode: "build",
    task: "build",
    prompt: "Inspect the current interface and polish it without making it look like a generic generated app. Improve visual hierarchy, spacing, responsive behavior, accessibility, hover/focus states, and empty/loading/error states. Implement the highest-impact improvements.",
  },
  {
    id: "fix-broken-flow",
    title: "Fix what feels broken",
    detail: "Trace dead controls, runtime failures, and confusing product paths.",
    mode: "review",
    task: "debug",
    prompt: "Audit the active workspace for broken or misleading functionality. Trace dead buttons, incomplete flows, runtime risks, mobile failures, and confusing feedback. Rank findings by user impact and fix the highest-impact issue when the evidence is clear.",
  },
  {
    id: "add-feature",
    title: "Add the next feature",
    detail: "Plan and implement one valuable feature that fits the product.",
    mode: "build",
    task: "build",
    prompt: "Study the current product and implement one high-value feature that a real user would expect next. Integrate it into the existing architecture and visual system, handle edge cases, and explain how to test it.",
  },
  {
    id: "mobile-pass",
    title: "Perfect the mobile path",
    detail: "Make the primary workflow work comfortably on a phone.",
    mode: "build",
    task: "mobile",
    prompt: "Audit and improve the primary mobile workflow. Make every important action reachable with touch, remove overflow and overlap, preserve useful context, and implement responsive behavior that feels intentionally designed for a phone.",
  },
  {
    id: "test-hardening",
    title: "Harden before release",
    detail: "Add targeted tests and repair failures without broad rewrites.",
    mode: "review",
    task: "release",
    prompt: "Inspect the workspace and identify the riskiest untested behavior. Add focused tests for those paths, run the relevant checks, and fix any concrete failures without unrelated rewrites.",
  },
  {
    id: "plan-change",
    title: "Plan a multi-file change",
    detail: "Map dependencies, risks, acceptance checks, and an ordered implementation path.",
    mode: "plan",
    task: "plan",
    prompt: "Inspect the workspace and plan the requested change before editing. Identify the affected files and dependencies, call out risky assumptions and approval boundaries, define acceptance checks, and produce an ordered implementation plan that another agent could execute without rediscovering the architecture.",
  },
  {
    id: "review-change",
    title: "Review the current change",
    detail: "Find concrete correctness, security, accessibility, and regression risks.",
    mode: "review",
    task: "review",
    prompt: "Review the current workspace changes as a strict maintainer. Prioritize concrete correctness, security, accessibility, performance, and regression risks. Cite exact files and behavior, avoid speculative style comments, and recommend the smallest safe fix for every actionable finding.",
  },
];
