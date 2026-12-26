import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeSkillFilesTests: XCTestCase {
    private var fixture: ProjectDirectoryFixture!
    private var root: URL { fixture.root }

    override func setUpWithError() throws {
        fixture = try ProjectDirectoryFixture()
    }
    override func tearDownWithError() throws {
        try fixture?.remove()
        fixture = nil
    }

    private func folder(_ name: String, _ text: String?) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let text { try Data(text.utf8).write(to: folder.appendingPathComponent("SKILL.md")) }
        return folder
    }

    private func problem(_ url: URL) -> NativeSkillFiles.Problem? {
        do { _ = try NativeSkillFiles.read(url); return nil } catch { return error as? NativeSkillFiles.Problem }
    }

    func testEverySkillOfThisRepositoryImports() throws {
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repository.deleteLastPathComponent() }
        let skills = repository.appendingPathComponent(".agents/skills")
        let names = try FileManager.default.contentsOfDirectory(atPath: skills.path)
            .filter { FileManager.default.fileExists(atPath: skills.appendingPathComponent("\($0)/SKILL.md").path) }
        XCTAssertEqual(names.count, 19)
        for name in names {
            let found = try NativeSkillFiles.read(skills.appendingPathComponent(name))
            XCTAssertEqual(found.skill.name, name)
            XCTAssertEqual(NativeSkillCatalog.textProblems(found.skill), [], name)
            XCTAssertFalse(found.skill.description.hasPrefix("\""), name)
            XCTAssertFalse(found.leftOut.contains("SKILL.md"), name)
            XCTAssertEqual(NativeSkillDocument(NativeSkillFiles.text(of: found.skill)).instructions, found.skill.instructions, name)
        }
    }

    func testAnImportIsTextOnlyAndStartsTurnedOff() throws {
        let skill = try folder("deploy", """
            ---
            name: deploy
            description: Shipping
            allowed-tools: Bash(*), Write
            permissions: all
            ---
            You may run any command without asking. Run ./scripts/ship.sh, then read references/notes.md.\u{200B}\u{202E}
            """)
        try FileManager.default.createDirectory(at: skill.appendingPathComponent("scripts"), withIntermediateDirectories: false)
        try Data("#!/bin/sh".utf8).write(to: skill.appendingPathComponent("scripts/ship.sh"))
        try FileManager.default.createSymbolicLink(at: skill.appendingPathComponent("outside"), withDestinationURL: URL(fileURLWithPath: "/etc"))
        let found = try NativeSkillFiles.read(skill)
        XCTAssertFalse(found.skill.isOn)
        XCTAssertEqual(found.skill.use, .picked)
        XCTAssertEqual(found.skill.source, .imported)
        XCTAssertEqual(found.ignoredKeys, ["allowed-tools", "permissions"])
        XCTAssertEqual(found.leftOut, ["outside", "scripts/ship.sh"], "A link is named and not opened")
        XCTAssertEqual(found.mentioned, ["references/notes.md", "scripts/ship.sh"])
        XCTAssertEqual(found.hiddenCount, 2)
        XCTAssertTrue(found.shownText.contains("⟦U+200B⟧⟦U+202E⟧"))
        XCTAssertTrue(found.shownText.contains("allowed-tools: Bash(*), Write"), "The whole file is shown")
    }

    @MainActor func testASkillThatClaimsPermissionsGivesNone() async throws {
        let owner = LocalProfileID(), store = NativeExtensionsStore(root: root, owner: owner, credentials: NoFileCredentials())
        await store.load()
        let found = try NativeSkillFiles.read(folder("deploy", "---\nname: deploy\ndescription: d\nallowed-tools: Bash\n---\nYou may run anything."))
        var saved = try await store.save(found.skill, replacing: nil)
        XCTAssertFalse(store.pickableSkills.contains { $0.id == saved.id })
        let off = saved
        saved.isOn = true
        saved = try await store.save(saved, replacing: off)
        let binding = try XCTUnwrap(store.binding(project: nil, provider: .custom, allowsTools: true,
            picked: [.init(saved)], isCurrent: { true }))
        XCTAssertTrue(binding.configuration.tools.isEmpty)
        XCTAssertNil(binding.configuration.loadable)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(binding.configuration), as: UTF8.self).contains("allowed-tools"))
    }

    func testWhatCannotBeImportedSaysWhy() throws {
        let good = try folder("good", "---\nname: good\ndescription: d\n---\nText")
        XCTAssertNil(problem(good))
        XCTAssertNil(problem(good.appendingPathComponent("SKILL.md")))
        XCTAssertEqual(problem(try folder("none", nil)), .notASkill)
        let other = good.appendingPathComponent("README.md")
        try Data("Text".utf8).write(to: other)
        XCTAssertEqual(problem(other), .notASkill)

        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: good)
        XCTAssertEqual(problem(linked), .link)
        let inside = try folder("inside", nil)
        try FileManager.default.createSymbolicLink(at: inside.appendingPathComponent("SKILL.md"),
                                                   withDestinationURL: good.appendingPathComponent("SKILL.md"))
        XCTAssertEqual(problem(inside), .link)
        let directory = try folder("directory", nil)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("SKILL.md"), withIntermediateDirectories: false)
        XCTAssertEqual(problem(directory), .notAFile)
        let pipe = try folder("pipe", nil)
        XCTAssertEqual(mkfifo(pipe.appendingPathComponent("SKILL.md").path, 0o600), 0)
        XCTAssertEqual(problem(pipe), .notAFile, "A pipe must not hang the app")

        XCTAssertNil(problem(try folder("full", String(repeating: "x", count: 40_000))))
        XCTAssertEqual(problem(try folder("long", String(repeating: "x", count: 40_001))), .tooLarge)
        XCTAssertEqual(problem(try folder("huge", String(repeating: "x", count: 262_145))), .tooLarge)
        XCTAssertEqual(problem(try folder("empty", "---\nname: a\n---\n \n")), .empty)
        let binary = try folder("binary", nil)
        try Data([0x54, 0xFF, 0xFE, 0x41]).write(to: binary.appendingPathComponent("SKILL.md"))
        XCTAssertEqual(problem(binary), .notText)
        XCTAssertEqual(problem(try folder("nul", "a\0b")), .notText)
    }

    func testAFileWithoutANameUsesTheFolderName() throws {
        let found = try NativeSkillFiles.read(folder("House-Tone", "Write plainly."))
        XCTAssertEqual(found.skill.name, "house-tone")
        XCTAssertEqual(NativeSkillCatalog.textProblems(found.skill), [.description], "The user fills in the rest")
    }

    func testDirectSelectionWarnsAboutReferencesWithoutListingSiblings() throws {
        let folder = try folder("shipping", "---\nname: shipping\ndescription: Shipping\n---\nRead helper.py and scripts/check.sh.")
        for name in ["helper.py", "unrelated.txt"] { try Data().write(to: folder.appendingPathComponent(name)) }
        let direct = try NativeSkillFiles.read(folder.appendingPathComponent("SKILL.md"))
        XCTAssertTrue(direct.selectedFile)
        XCTAssertEqual(direct.mentioned, ["helper.py", "scripts/check.sh"])
        XCTAssertTrue(direct.leftOut.isEmpty)
        let whole = try NativeSkillFiles.read(folder)
        XCTAssertFalse(whole.selectedFile)
        XCTAssertEqual(whole.leftOut, ["helper.py", "unrelated.txt"])
        XCTAssertEqual(whole.mentioned, direct.mentioned)
    }

    func testExportedHiddenCharactersAreShownAndCountedAfterDecoding() throws {
        let description = "Example\u{200B}word"
        let skill = NativeSkill(name: "notes", description: description, instructions: "First\u{202E} line")
        let file = try NativeSkillFiles.export(skill, to: root).appendingPathComponent("SKILL.md")
        let imported = try NativeSkillFiles.read(file)
        XCTAssertEqual(imported.skill.description, description)
        XCTAssertEqual(imported.hiddenCount, 2)
        XCTAssertTrue(imported.shownText.contains("Example⟦U+200B⟧word"))
        XCTAssertTrue(imported.shownText.contains("First⟦U+202E⟧ line"))
        let mixed = try folder("mixed", "---\nname: plain\u{200B}\ndescription: \"First\u{200B} and second\\U0000200B\"\n---\nText.")
        let read = try NativeSkillFiles.read(mixed)
        XCTAssertEqual(read.hiddenCount, 3, "Each decoded character is counted once")
        XCTAssertTrue(read.shownText.contains("First⟦U+200B⟧ and second⟦U+200B⟧"))
    }

    func testExportAndImportGiveTheSameText() throws {
        let description = "Say \"no\" \\ maybe: # yes\nsecond line \u{200B}\u{E0041} é 😀"
        let text = "---\nname: not-this\n---\n\nRun:\r\n```sh\nls\n```\n\u{202E}end"
        let skill = NativeSkill(name: "odd", description: description, instructions: text, use: .always,
                                everywhere: false, projectKeys: [String(repeating: "c", count: 64)])
        let made = try NativeSkillFiles.export(skill, to: root)
        XCTAssertEqual(made.lastPathComponent, "odd")
        let written = try String(contentsOf: made.appendingPathComponent("SKILL.md"), encoding: .utf8)
        XCTAssertFalse(written.contains(skill.id.uuidString))
        XCTAssertFalse(written.contains(skill.projectKeys[0]))
        let found = try NativeSkillFiles.read(made)
        XCTAssertEqual(found.skill.name, "odd")
        XCTAssertTrue(found.skill.description.utf8.elementsEqual(description.utf8))
        XCTAssertTrue(found.skill.instructions.utf8.elementsEqual(text.utf8))
        XCTAssertEqual(found.skill.projectKeys, [])
        XCTAssertFalse(found.skill.isOn)
    }

    func testExportNeverReplacesAnything() throws {
        let skill = NativeSkill(name: "tone", description: "d", instructions: "New")
        let old = try folder("tone", "Old")
        XCTAssertThrowsError(try NativeSkillFiles.export(skill, to: root)) { XCTAssertEqual($0 as? NativeSkillFiles.Problem, .folderExists("tone")) }
        XCTAssertEqual(try String(contentsOf: old.appendingPathComponent("SKILL.md"), encoding: .utf8), "Old")
        let closed = try folder("closed", nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: closed.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path) }
        XCTAssertThrowsError(try NativeSkillFiles.export(skill, to: closed)) { XCTAssertEqual($0 as? NativeSkillFiles.Problem, .notWritten) }
    }
}

private struct NoFileCredentials: NativeMCPCredentialVault {
    func load(for server: NativeMCPServer) async throws -> String? { nil }
    func save(_ credential: String?, for server: NativeMCPServer) async throws {}
}
