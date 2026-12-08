import assert from "node:assert/strict";
import { readFile, readdir, stat } from "node:fs/promises";
import path from "node:path";

interface ModuleBudgetException {
  ceiling: number;
  owner: string;
  reason: string;
  remediation: string;
  removeByGate: string;
}

interface ModuleBudgetLedger {
  version: number;
  lineBudget: number;
  roots: string[];
  exceptions: Record<string, ModuleBudgetException>;
}

const repositoryRoot = process.cwd();
const ledgerPath = path.join(repositoryRoot, "docs/quality/ui-module-budget.json");
const ledger = JSON.parse(await readFile(ledgerPath, "utf8")) as ModuleBudgetLedger;

assert.equal(ledger.version, 1, "the UI module budget ledger must use the supported schema");
assert.equal(ledger.lineBudget, 600, "the documented stateful UI module target must remain 600 lines");
assert.ok(ledger.roots.length > 0, "the UI module budget must scan at least one source root");

async function collectSourceModules(directory: string): Promise<string[]> {
  const entries = await readdir(directory, { withFileTypes: true });
  const modules: string[] = [];
  for (const entry of entries) {
    const absolutePath = path.join(directory, entry.name);
    if (entry.isDirectory()) {
      modules.push(...await collectSourceModules(absolutePath));
    } else if (/\.(?:ts|tsx)$/.test(entry.name)) {
      modules.push(path.relative(repositoryRoot, absolutePath));
    }
  }
  return modules;
}

function countLines(source: string): number {
  return source.length === 0 ? 0 : source.split(/\r?\n/).length;
}

const modules = (await Promise.all(
  ledger.roots.map(async (root) => {
    const absoluteRoot = path.join(repositoryRoot, root);
    assert.equal((await stat(absoluteRoot)).isDirectory(), true, `budget root must exist: ${root}`);
    return collectSourceModules(absoluteRoot);
  }),
)).flat().sort();

const measured = new Map<string, number>();
for (const modulePath of modules) {
  measured.set(modulePath, countLines(await readFile(path.join(repositoryRoot, modulePath), "utf8")));
}

for (const [modulePath, exception] of Object.entries(ledger.exceptions)) {
  const lines = measured.get(modulePath);
  assert.notEqual(lines, undefined, `documented exception must point to a scanned module: ${modulePath}`);
  assert.ok(exception.ceiling > ledger.lineBudget, `${modulePath} exception ceiling must exceed the shared budget`);
  assert.ok(exception.owner.trim().length > 0, `${modulePath} exception must name an owner`);
  assert.ok(exception.reason.trim().length >= 40, `${modulePath} exception must document a concrete reason`);
  assert.ok(exception.remediation.trim().length >= 40, `${modulePath} exception must document its removal work`);
  assert.ok(exception.removeByGate.trim().length > 0, `${modulePath} exception must name a removal gate`);
  assert.ok(lines! > ledger.lineBudget, `${modulePath} is back within budget; remove its stale exception`);
  assert.ok(lines! <= exception.ceiling, `${modulePath} has ${lines} lines and exceeded its ${exception.ceiling}-line exception ceiling`);
}

const violations = [...measured.entries()].filter(([modulePath, lines]) => (
  lines > ledger.lineBudget && !(modulePath in ledger.exceptions)
));

assert.deepEqual(
  violations,
  [],
  `undocumented UI modules exceed ${ledger.lineBudget} lines:\n${violations.map(([file, lines]) => `- ${file}: ${lines}`).join("\n")}`,
);

const largestCompliant = [...measured.entries()]
  .filter(([modulePath]) => !(modulePath in ledger.exceptions))
  .sort((left, right) => right[1] - left[1])[0];

console.log(
  `Fusion UI module budget passed: ${measured.size} modules checked, `
  + `${Object.keys(ledger.exceptions).length} bounded exceptions, `
  + `largest compliant module ${largestCompliant?.[0] ?? "none"} (${largestCompliant?.[1] ?? 0}/${ledger.lineBudget}).`,
);
