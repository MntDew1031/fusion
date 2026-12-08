import Foundation
import XCTest
@testable import FusionCore

final class NativeExtensionModelsTests: XCTestCase {
    func testSkillNormalizationAndCatalogLimits() throws {
        let key = String(repeating: "a", count: 64)
        let keys = (0..<32).map { "project-\($0)" }
        let skill = NativeExtensionSkill(name: " release-check ", description: " Use at release. ",
            instructions: " Review ✅ ", enabledProjectKeys: [key] + keys + [key])
        XCTAssertThrowsError(try NativeExtensionValidation.normalizedSkill(skill, in: [])) {
            XCTAssertEqual($0 as? NativeExtensionValidationError, .tooManyProjects)
        }
        var withinLimit = skill
        withinLimit.enabledProjectKeys = keys + [keys[0]]
        let saved = try NativeExtensionValidation.normalizedSkill(withinLimit, in: [])
        XCTAssertEqual(saved.name, "release-check")
        XCTAssertEqual(saved.description, "Use at release.")
        XCTAssertEqual(saved.instructions, "Review ✅")
        XCTAssertEqual(saved.enabledProjectKeys, keys.sorted())

        let duplicate = NativeExtensionSkill(name: "release-check", description: "Another", instructions: "x")
        XCTAssertThrowsError(try NativeExtensionValidation.normalizedSkill(duplicate, in: [saved])) {
            XCTAssertEqual($0 as? NativeExtensionValidationError, .duplicateName)
        }
        let full = (0..<24).map { NativeExtensionSkill(name: "skill-\($0)", description: "d", instructions: "x") }
        XCTAssertThrowsError(try NativeExtensionValidation.normalizedSkill(duplicate, in: full)) {
            XCTAssertEqual($0 as? NativeExtensionValidationError, .tooManySkills)
        }
        XCTAssertNoThrow(try NativeExtensionValidation.normalizedSkill(full[0], in: full))
    }

    func testUTF16FieldLimitAndUTF8AggregateBudget() throws {
        let emoji = String(repeating: "😀", count: 10_001)
        XCTAssertThrowsError(try NativeExtensionValidation.normalizedSkill(
            NativeExtensionSkill(name: "emoji", description: "d", instructions: emoji), in: [])) {
            XCTAssertEqual($0 as? NativeExtensionValidationError, .invalidInstructions)
        }
        let instruction = String(repeating: "é", count: 20_000)
        let existing = (0..<3).map {
            NativeExtensionSkill(name: "skill-\($0)", description: "d", instructions: instruction)
        }
        XCTAssertNoThrow(try NativeExtensionValidation.normalizedSkill(existing[0], in: existing))
        XCTAssertThrowsError(try NativeExtensionValidation.normalizedSkill(
            NativeExtensionSkill(name: "extra", description: "d", instructions: "x"), in: existing)) {
            XCTAssertEqual($0 as? NativeExtensionValidationError, .instructionBudget)
        }
    }

    func testRunbookStepOrderAndExactCompiledText() throws {
        let first = NativeExtensionRunbookStep(title: " Inspect ", instructions: " Read source ")
        let second = NativeExtensionRunbookStep(title: " Verify ", instructions: " Run checks ")
        var runbook = NativeExtensionRunbook(name: " release ", description: " Prepare a release. ",
            steps: [first, second], enabledProjectKeys: ["project-a"])
        runbook.steps.swapAt(0, 1)
        let saved = try NativeExtensionValidation.normalizedRunbook(runbook, in: [])
        XCTAssertEqual(saved.steps.map(\.id), [second.id, first.id])
        let prompt = try NativeExtensionValidation.compiledPrompt(
            for: saved, workspaceLabel: " Project A ", objective: " Ship version 2 ")
        XCTAssertTrue(prompt.hasPrefix("Run the reusable Fusion workflow `release` in workspace `Project A`.\n\nPrepare a release.\n\n\nCurrent objective:\nShip version 2\n\n\nFollow the ordered steps below."))
        XCTAssertTrue(prompt.contains("## Step 1: Verify\nRun checks\n\n## Step 2: Inspect\nRead source"))
        XCTAssertTrue(prompt.hasSuffix("## Completion report\n\nSummarize the result of every step, changed files, verification evidence, and remaining risk."))
    }

    func testRunbookValidationAndSeparateInstructionBudget() throws {
        let one = NativeExtensionRunbookStep(title: "One", instructions: "x")
        let duplicateSteps = NativeExtensionRunbook(name: "duplicate", description: "d", steps: [one, one])
        XCTAssertThrowsError(try NativeExtensionValidation.normalizedRunbook(duplicateSteps, in: [])) {
            XCTAssertEqual($0 as? NativeExtensionValidationError, .duplicateStepID)
        }
        let longStep = NativeExtensionRunbookStep(title: "One", instructions: String(repeating: "x", count: 4_001))
        XCTAssertThrowsError(try NativeExtensionValidation.normalizedRunbook(
            NativeExtensionRunbook(name: "long", description: "d", steps: [longStep]), in: [])) {
            XCTAssertEqual($0 as? NativeExtensionValidationError, .invalidStep)
        }
        let full = (0..<5).map { index in
            NativeExtensionRunbook(name: "run-\(index)", description: "d", steps: (0..<6).map { step in
                NativeExtensionRunbookStep(title: "Step \(step)", instructions: String(repeating: "x", count: 4_000))
            })
        }
        XCTAssertThrowsError(try NativeExtensionValidation.normalizedRunbook(
            NativeExtensionRunbook(name: "extra", description: "d", steps: [one]), in: full)) {
            XCTAssertEqual($0 as? NativeExtensionValidationError, .instructionBudget)
        }
        let maximumCount = (0..<16).map { index in
            NativeExtensionRunbook(name: "run-\(index)", description: "d", steps: [one])
        }
        XCTAssertThrowsError(try NativeExtensionValidation.normalizedRunbook(
            NativeExtensionRunbook(name: "extra", description: "d", steps: [one]), in: maximumCount)) {
            XCTAssertEqual($0 as? NativeExtensionValidationError, .tooManyRunbooks)
        }
    }

    func testSkillSubscriptionFormatMatchesWebContract() {
        XCTAssertEqual(NativeExtensionValidation.formatSkillsForSubscription([]),
                       "No user-managed skills are enabled for this workspace.")
        let skill = NativeExtensionSkill(name: "review", description: "Review code", instructions: "Check errors")
        XCTAssertEqual(NativeExtensionValidation.formatSkillsForSubscription([skill]),
                       "User-managed skills enabled for this workspace:\n\n<skill name=\"review\">\nDescription: Review code\nCheck errors\n</skill>")
    }
}
