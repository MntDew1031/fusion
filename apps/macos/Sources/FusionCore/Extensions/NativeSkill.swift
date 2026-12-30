import Foundation

/// Reusable guidance the user manages. A skill is text only: it never carries permissions.
public struct NativeSkill: Codable, Equatable, Identifiable, Sendable {
    /// When a chat gets the skill without the user picking it.
    public enum Use: String, Codable, CaseIterable, Sendable { case picked, helpful, always }
    public enum Source: String, Codable, Sendable { case written, imported, created }

    public var id: UUID
    public var name: String
    public var description: String
    public var instructions: String
    /// An off skill can be neither picked nor loaded.
    public var isOn: Bool
    public var use: Use
    public var everywhere: Bool
    public var projectKeys: [String]
    public var source: Source

    public init(id: UUID = UUID(), name: String = "", description: String = "", instructions: String = "",
                isOn: Bool = true, use: Use = .picked, everywhere: Bool = false, projectKeys: [String] = [],
                source: Source = .written) {
        self.id = id; self.name = name; self.description = description; self.instructions = instructions
        self.isOn = isOn; self.use = use; self.everywhere = everywhere; self.projectKeys = projectKeys
        self.source = source
    }

    /// Extensions skills were sent with every message of their Projects, so they stay "Always".
    public init(copying old: NativeExtensionSkill) {
        self.init(id: old.id, name: old.name, description: old.description, instructions: old.instructions,
                  use: old.enabledProjectKeys.isEmpty ? .picked : .always, projectKeys: old.enabledProjectKeys)
    }

    public func applies(_ use: Use, toProject key: String?) -> Bool {
        isOn && self.use == use && (everywhere || key.map(projectKeys.contains) == true)
    }

    /// About four characters for each token, the estimate Fusion uses elsewhere.
    public var estimatedTokens: Int { (instructions.utf8.count + description.utf8.count + 3) / 4 }
}

public struct NativeSkillCatalog: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let skillLimit = 100
    public static let descriptionLimit = 1_024
    public static let instructionLimit = 40_000
    public static let totalBytes = 1_048_576
    public static let alwaysBytes = 120_000

    public enum Problem: Error, Equatable, LocalizedError {
        case name, nameTaken(String), nameReserved, description, instructions, tooMany, tooLarge, alwaysTooLarge, projects

        public var errorDescription: String? {
            switch self {
            case .name: "Use a name of 1 to 64 lowercase letters, numbers or single hyphens."
            case .nameTaken(let name): "You already have a skill named \(name)."
            case .nameReserved: "\(NativeSkill.creatorName) is built into Fusion. Use another name."
            case .description: "Say when to use it, in 1 to 1,024 characters."
            case .instructions: "Write instructions of 1 to 40,000 characters."
            case .tooMany: "Fusion keeps up to 100 skills. Delete one to add another."
            case .tooLarge: "Your skills together are larger than 1 MB. Shorten or delete one."
            case .alwaysTooLarge: "Skills set to Always can hold 120 KB together. Shorten one or change when it is used."
            case .projects: "A skill can be used in up to 32 chosen Projects."
            }
        }
    }

    public let version: Int
    public let owner: LocalProfileID
    public var revision: UInt64
    public private(set) var skills: [NativeSkill]
    /// The kept file this one replaced, until the user has seen the notice about it.
    public var recoveredFrom: String?
    /// Set when the user turned "Create a skill" off. The skill itself is never saved.
    public var creatorIsOff: Bool?

    public init(owner: LocalProfileID, copying old: [NativeExtensionSkill] = []) {
        version = Self.currentVersion; self.owner = owner; revision = 0
        skills = old.map(NativeSkill.init(copying:))
        sort()
    }

    /// The old skills say nothing about what the user changed later, so all of them come back turned off.
    public init(owner: LocalProfileID, recovering old: [NativeExtensionSkill], from file: String) {
        self.init(owner: owner, copying: old)
        for index in skills.indices { skills[index].isOn = false }
        creatorIsOff = true
        recoveredFrom = file
    }

    public init(owner: LocalProfileID, offeringMovedSkills skills: [NativeSkill], from file: String) {
        self.init(owner: owner)
        self.skills = skills.map { original in
            var skill = original
            skill.isOn = false
            skill.projectKeys = []
            return skill
        }
        creatorIsOff = true
        recoveredFrom = file
    }

    /// Adds or replaces a skill after checking it against the others.
    @discardableResult public mutating func save(_ candidate: NativeSkill) throws -> NativeSkill {
        let saved = try Self.checked(candidate, among: skills)
        skills.removeAll { $0.id == saved.id }
        skills.append(saved)
        sort()
        return saved
    }

    public mutating func remove(_ id: UUID) { skills.removeAll { $0.id == id } }

    /// What a saved file must hold. Text is not judged again, so a copied skill never makes the file unreadable.
    public func validate() throws {
        guard skills.count <= Self.skillLimit, Set(skills.map(\.id)).count == skills.count else { throw Problem.tooMany }
        guard !skills.contains(where: \.isBuiltIn) else { throw Problem.nameReserved }
        guard Set(skills.map(\.name)).count == skills.count, skills.allSatisfy({ Self.isValidName($0.name) }) else { throw Problem.name }
        guard skills.reduce(0, { $0 + Self.size($1) }) <= Self.totalBytes else { throw Problem.tooLarge }
    }

    public static func isValidName(_ name: String) -> Bool {
        name.utf8.count <= 64 && name.range(of: #"\A[a-z0-9]+(?:-[a-z0-9]+)*\z"#, options: .regularExpression) != nil
    }

    /// What is wrong with the text itself, for the fields of an editor.
    public static func textProblems(_ skill: NativeSkill) -> [Problem] {
        let name = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
        func fits(_ text: String, _ limit: Int) -> Bool {
            (1...limit).contains(text.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count)
        }
        return (isValidName(name) ? [] : [.name]) + (fits(skill.description, descriptionLimit) ? [] : [.description])
            + (fits(skill.instructions, instructionLimit) ? [] : [.instructions])
    }

    public static func checked(_ candidate: NativeSkill, among all: [NativeSkill]) throws -> NativeSkill {
        let others = all.filter { $0.id != candidate.id }
        var skill = candidate
        skill.name = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
        skill.description = skill.description.trimmingCharacters(in: .whitespacesAndNewlines)
        skill.instructions = skill.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        skill.projectKeys = Array(Set(skill.projectKeys)).sorted()
        guard isValidName(skill.name) else { throw Problem.name }
        // A skill that had the name before Fusion did keeps it.
        guard !skill.isBuiltIn, skill.name != NativeSkill.creatorName
                || all.contains(where: { $0.id == skill.id && $0.name == skill.name }) else { throw Problem.nameReserved }
        guard !others.contains(where: { $0.name == skill.name }) else { throw Problem.nameTaken(skill.name) }
        guard (1...descriptionLimit).contains(skill.description.utf16.count) else { throw Problem.description }
        guard (1...instructionLimit).contains(skill.instructions.utf16.count) else { throw Problem.instructions }
        guard skill.projectKeys.count <= 32, skill.projectKeys.allSatisfy({
            $0.range(of: #"\A[a-z0-9-]{1,120}\z"#, options: .regularExpression) != nil
        }) else { throw Problem.projects }
        guard others.count < skillLimit else { throw Problem.tooMany }
        guard others.reduce(size(skill), { $0 + size($1) }) <= totalBytes else { throw Problem.tooLarge }
        if skill.isOn, skill.use == .always {
            let always = others.filter { $0.isOn && $0.use == .always }
            guard always.reduce(skill.instructions.utf8.count, { $0 + $1.instructions.utf8.count }) <= alwaysBytes else {
                throw Problem.alwaysTooLarge
            }
        }
        return skill
    }

    /// A free name for a copy: release-notes-copy, release-notes-copy-2 and so on.
    public func copyName(of name: String) -> String {
        let taken = Set(skills.map(\.name))
        for number in 1...(Self.skillLimit + 1) {
            let suffix = number == 1 ? "-copy" : "-copy-\(number)"
            var base = String(name.prefix(64 - suffix.count))
            while base.hasSuffix("-") { base.removeLast() }
            if !taken.contains(base + suffix) { return base + suffix }
        }
        return name
    }

    private static func size(_ skill: NativeSkill) -> Int {
        skill.name.utf8.count + skill.description.utf8.count + skill.instructions.utf8.count
    }
    private mutating func sort() { skills.sort { $0.name < $1.name } }
}
