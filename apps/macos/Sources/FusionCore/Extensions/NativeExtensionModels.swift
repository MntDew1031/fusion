import Foundation

public struct NativeExtensionSkill: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var description: String
    public var instructions: String
    public var enabledProjectKeys: [String]

    public init(id: UUID = UUID(), name: String, description: String, instructions: String,
                enabledProjectKeys: [String] = []) {
        self.id = id
        self.name = name
        self.description = description
        self.instructions = instructions
        self.enabledProjectKeys = enabledProjectKeys
    }
}

public struct NativeExtensionRunbookStep: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var instructions: String

    public init(id: UUID = UUID(), title: String, instructions: String) {
        self.id = id
        self.title = title
        self.instructions = instructions
    }
}

public struct NativeExtensionRunbook: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var description: String
    public var steps: [NativeExtensionRunbookStep]
    public var enabledProjectKeys: [String]

    public init(id: UUID = UUID(), name: String, description: String,
                steps: [NativeExtensionRunbookStep], enabledProjectKeys: [String] = []) {
        self.id = id
        self.name = name
        self.description = description
        self.steps = steps
        self.enabledProjectKeys = enabledProjectKeys
    }
}

public enum NativeExtensionValidationError: Error, Equatable, LocalizedError {
    case invalidName
    case invalidDescription
    case invalidInstructions
    case invalidStep
    case invalidProjectKey
    case tooManyProjects
    case tooManySkills
    case tooManyRunbooks
    case tooManySteps
    case duplicateName
    case duplicateStepID
    case instructionBudget
    case invalidWorkspaceLabel
    case invalidObjective
    case compiledPromptTooLong

    public var errorDescription: String? {
        switch self {
        case .invalidName: "Use a unique lowercase ID of 1–64 letters, numbers, or single hyphens."
        case .invalidDescription: "Enter a description of 1–600 characters."
        case .invalidInstructions: "Instructions exceed the allowed length or are empty."
        case .invalidStep: "Each step needs a title of 1–80 characters and instructions of 1–4,000 characters."
        case .invalidProjectKey: "The project key is invalid."
        case .tooManyProjects: "An extension can be enabled for at most 32 projects."
        case .tooManySkills: "Fusion supports at most 24 skills per identity."
        case .tooManyRunbooks: "Each Fusion identity can save up to 16 workflows."
        case .tooManySteps: "A workflow needs 1–6 steps."
        case .duplicateName: "An extension with this name already exists in its catalog."
        case .duplicateStepID: "Workflow steps must have distinct IDs."
        case .instructionBudget: "The library exceeds Fusion's 120 KB instruction budget."
        case .invalidWorkspaceLabel: "Enter a workspace label of 1–120 characters."
        case .invalidObjective: "The current objective may contain at most 1,000 characters."
        case .compiledPromptTooLong: "The compiled workflow exceeds 30,000 characters."
        }
    }
}

public enum NativeExtensionValidation {
    public static let skillLimit = 24
    public static let runbookLimit = 16
    public static let stepLimit = 6
    public static let instructionBudget = 120_000
    private static let javascriptWhitespace = CharacterSet(charactersIn:
        "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")

    public static func slugifiedNameInput(_ value: String) -> String {
        var result = ""
        for scalar in value.lowercased().unicodeScalars {
            let character = scalar.value
            if (97...122).contains(character) || (48...57).contains(character) {
                result.append(String(scalar))
            } else if result.last != "-" {
                result.append("-")
            }
        }
        return result
    }

    public static func normalizedSkill(_ candidate: NativeExtensionSkill,
                                       in catalog: [NativeExtensionSkill]) throws -> NativeExtensionSkill {
        if !catalog.contains(where: { $0.id == candidate.id }) && catalog.count >= skillLimit {
            throw NativeExtensionValidationError.tooManySkills
        }
        var skill = candidate
        skill.name = trimmed(skill.name)
        skill.description = trimmed(skill.description)
        skill.instructions = trimmed(skill.instructions)
        try validateName(skill.name)
        guard validLength(skill.description, 1...600) else { throw NativeExtensionValidationError.invalidDescription }
        guard validLength(skill.instructions, 1...20_000) else { throw NativeExtensionValidationError.invalidInstructions }
        guard !catalog.contains(where: { $0.id != skill.id && $0.name == skill.name }) else {
            throw NativeExtensionValidationError.duplicateName
        }
        skill.enabledProjectKeys = try normalizedProjectKeys(skill.enabledProjectKeys)
        let others = catalog.filter { $0.id != skill.id }
        guard others.reduce(skill.instructions.utf8.count, { $0 + $1.instructions.utf8.count }) <= instructionBudget else {
            throw NativeExtensionValidationError.instructionBudget
        }
        return skill
    }

    public static func normalizedRunbook(_ candidate: NativeExtensionRunbook,
                                         in catalog: [NativeExtensionRunbook]) throws -> NativeExtensionRunbook {
        if !catalog.contains(where: { $0.id == candidate.id }) && catalog.count >= runbookLimit {
            throw NativeExtensionValidationError.tooManyRunbooks
        }
        var runbook = candidate
        runbook.name = trimmed(runbook.name)
        runbook.description = trimmed(runbook.description)
        try validateName(runbook.name)
        guard validLength(runbook.description, 1...600) else { throw NativeExtensionValidationError.invalidDescription }
        guard (1...stepLimit).contains(runbook.steps.count) else { throw NativeExtensionValidationError.tooManySteps }
        guard !catalog.contains(where: { $0.id != runbook.id && $0.name == runbook.name }) else {
            throw NativeExtensionValidationError.duplicateName
        }
        guard Set(runbook.steps.map(\.id)).count == runbook.steps.count else {
            throw NativeExtensionValidationError.duplicateStepID
        }
        for index in runbook.steps.indices {
            runbook.steps[index].title = trimmed(runbook.steps[index].title)
            runbook.steps[index].instructions = trimmed(runbook.steps[index].instructions)
            guard validLength(runbook.steps[index].title, 1...80),
                  validLength(runbook.steps[index].instructions, 1...4_000) else {
                throw NativeExtensionValidationError.invalidStep
            }
        }
        runbook.enabledProjectKeys = try normalizedProjectKeys(runbook.enabledProjectKeys)
        let total = catalog.filter { $0.id != runbook.id }.flatMap(\.steps)
            .reduce(runbook.steps.reduce(0) { $0 + $1.instructions.utf8.count }) {
                $0 + $1.instructions.utf8.count
            }
        guard total <= instructionBudget else { throw NativeExtensionValidationError.instructionBudget }
        return runbook
    }

    public static func compiledPrompt(for runbook: NativeExtensionRunbook,
                                      workspaceLabel: String, objective: String = "") throws -> String {
        let normalized = try normalizedRunbook(runbook, in: [])
        let label = trimmed(workspaceLabel)
        let goal = trimmed(objective)
        guard validLength(label, 1...120) else { throw NativeExtensionValidationError.invalidWorkspaceLabel }
        guard goal.utf16.count <= 1_000 else { throw NativeExtensionValidationError.invalidObjective }
        let objectivePart = goal.isEmpty ? "" : "\nCurrent objective:\n\(goal)\n"
        let steps = normalized.steps.enumerated().map { index, step in
            "## Step \(index + 1): \(step.title)\n\(step.instructions)"
        }.joined(separator: "\n\n")
        let prompt = [
            "Run the reusable Fusion workflow `\(normalized.name)` in workspace `\(label)`.",
            normalized.description,
            objectivePart,
            "Follow the ordered steps below. State which step is active, preserve evidence from tool calls, and stop with a clear blocker if a step cannot complete. Do not bypass Fusion approvals or workspace boundaries. Use the registered verification workflow for checks when appropriate.",
            steps,
            "## Completion report",
            "Summarize the result of every step, changed files, verification evidence, and remaining risk.",
        ].filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard prompt.utf16.count <= 30_000 else { throw NativeExtensionValidationError.compiledPromptTooLong }
        return prompt
    }

    public static func formatSkillsForSubscription(_ skills: [NativeExtensionSkill]) -> String {
        guard !skills.isEmpty else { return "No user-managed skills are enabled for this workspace." }
        return "User-managed skills enabled for this workspace:\n" + skills.map { skill in
            "\n<skill name=\"\(skill.name)\">\nDescription: \(skill.description)\n\(skill.instructions)\n</skill>"
        }.joined(separator: "\n")
    }

    private static func normalizedProjectKeys(_ keys: [String]) throws -> [String] {
        let unique = Array(Set(keys))
        guard unique.count <= 32 else { throw NativeExtensionValidationError.tooManyProjects }
        guard unique.allSatisfy({ key in
            validLength(key, 1...120) && key.unicodeScalars.allSatisfy { scalar in
                (97...122).contains(scalar.value) || (48...57).contains(scalar.value) || scalar.value == 45
            }
        }) else { throw NativeExtensionValidationError.invalidProjectKey }
        return unique.sorted()
    }

    private static func validateName(_ name: String) throws {
        guard validLength(name, 1...64),
              name.first != "-", name.last != "-", !name.contains("--"),
              name.unicodeScalars.allSatisfy({ scalar in
                  (97...122).contains(scalar.value) || (48...57).contains(scalar.value) || scalar.value == 45
              }) else { throw NativeExtensionValidationError.invalidName }
    }

    private static func validLength(_ value: String, _ length: ClosedRange<Int>) -> Bool {
        length.contains(value.utf16.count)
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: javascriptWhitespace)
    }
}
