import Foundation
import XCTest
@testable import FusionCore

final class NativeSkillTests: XCTestCase {
    func testPlainYAMLCommentsAndLiteralHashes() {
        let plain = NativeSkillDocument("""
            ---
            name: ship # release helper
            description: Shipping v1#beta\t# comment
              this is another line
            ---
            Write notes. # Keep this in the body.
            """)
        XCTAssertEqual(plain.name, "ship")
        XCTAssertEqual(plain.description, "Shipping v1#beta")
        XCTAssertEqual(plain.instructions, "Write notes. # Keep this in the body.")
        for (frontMatter, expected) in [
            ("'Use # and ''quotes''' # comment", "Use # and 'quotes'"),
            ("\"Use # and \\\"quotes\\\"\" # comment", "Use # and \"quotes\""),
            ("| # comment\n  Use # literally\n  # Also here", "Use # literally\n# Also here"),
            ("> # comment\n  Use # literally\n  # Also here", "Use # literally # Also here"),
            ("Keep this\n  and this # comment\n  not this", "Keep this and this"),
            ("# Only a comment", ""),
            ("# Comment before the value\n  starts here # Ends here", "starts here"),
            ("\n  # Ignore this\n  'Use # literally' # End", "Use # literally"),
        ] {
            XCTAssertEqual(NativeSkillDocument("---\nname: ship\ndescription: \(frontMatter)\n---\nBody").description, expected)
        }
    }

    private func skill(_ name: String, text: String = "Do it.", use: NativeSkill.Use = .picked) -> NativeSkill {
        NativeSkill(name: name, description: "When it fits", instructions: text, use: use)
    }

    func testCopiedSkillsKeepHowTheyWereUsed() throws {
        let project = String(repeating: "a", count: 64)
        let used = NativeExtensionSkill(name: "used", description: "d", instructions: "i", enabledProjectKeys: [project])
        let unused = NativeExtensionSkill(name: "unused", description: "d", instructions: "i")
        let catalog = NativeSkillCatalog(owner: LocalProfileID(), copying: [used, unused])
        XCTAssertEqual(catalog.skills.map(\.name), ["unused", "used"])
        XCTAssertEqual(catalog.skills.map(\.id), [unused.id, used.id])
        XCTAssertEqual(catalog.skills.map(\.use), [.picked, .always])
        XCTAssertTrue(catalog.skills[1].applies(.always, toProject: project))
        XCTAssertFalse(catalog.skills[1].applies(.always, toProject: nil))
        try catalog.validate()
    }

    func testANewSkillStartsPickedOnly() {
        XCTAssertEqual(NativeSkill().use, .picked)
        XCTAssertTrue(NativeSkill().isOn)
    }

    func testLimits() throws {
        var catalog = NativeSkillCatalog(owner: LocalProfileID())
        func problem(_ skill: NativeSkill) -> NativeSkillCatalog.Problem? {
            do { _ = try NativeSkillCatalog.checked(skill, among: catalog.skills); return nil }
            catch { return error as? NativeSkillCatalog.Problem }
        }
        XCTAssertNil(problem(skill("a", text: String(repeating: "x", count: 40_000))))
        XCTAssertEqual(problem(skill("a", text: String(repeating: "x", count: 40_001))), .instructions)
        XCTAssertEqual(problem(skill("A b")), .name)
        XCTAssertEqual(problem(skill("a--b")), .name)
        XCTAssertEqual(problem(skill("")), .name)
        var long = skill("a"); long.description = String(repeating: "d", count: 1_025)
        XCTAssertEqual(problem(long), .description)
        for index in 0..<3 { try catalog.save(skill("always-\(index)", text: String(repeating: "x", count: 40_000), use: .always)) }
        XCTAssertEqual(problem(skill("one-more", use: .always)), .alwaysTooLarge)
        XCTAssertNil(problem(skill("one-more")), "Only Always skills count")
        XCTAssertEqual(problem(skill("always-1")), .nameTaken("always-1"))
        for index in 3..<100 { try catalog.save(skill("skill-\(index)")) }
        XCTAssertEqual(problem(skill("too-many")), .tooMany)
        var edited = catalog.skills[0]; edited.description = "Changed"
        XCTAssertNil(problem(edited), "A full library can still be edited")
    }

    func testCopyNamesAreFreeAndValid() throws {
        var catalog = NativeSkillCatalog(owner: LocalProfileID())
        try catalog.save(skill("notes"))
        XCTAssertEqual(catalog.copyName(of: "notes"), "notes-copy")
        try catalog.save(skill("notes-copy"))
        XCTAssertEqual(catalog.copyName(of: "notes"), "notes-copy-2")
        let long = String(repeating: "a", count: 58) + "-bcdef"
        XCTAssertTrue(NativeSkillCatalog.isValidName(catalog.copyName(of: long)))
    }

    func testSkillFileText() {
        let document = NativeSkillDocument("""
            ---
            # a comment
            name: release-notes
            description: "Writing \\"notes\\": caf\\u00e9 \\ud83d\\ude00"
            allowed-tools: Bash(*), Write
            metadata:
              name: other
              author: someone
            ---

            First line.

            ---
            Last line.
            """)
        XCTAssertEqual(document.name, "release-notes", "A nested value is not the name")
        XCTAssertEqual(document.description, "Writing \"notes\": café 😀")
        XCTAssertEqual(document.instructions, "First line.\n\n---\nLast line.")
        XCTAssertEqual(document.ignoredKeys, ["allowed-tools", "metadata"])
    }

    func testSkillFileForms() {
        func description(_ lines: String) -> String { NativeSkillDocument("---\nname: a\n\(lines)\n---\nText").description }
        XCTAssertEqual(description("description: \"Use it: always #1\""), "Use it: always #1")
        XCTAssertEqual(description("description: one\n  two"), "one two")
        XCTAssertEqual(description("description: >-\n  one\n  two\n\n  three"), "one two\nthree")
        XCTAssertEqual(description("description: |\n  one\n    two"), "one\n  two")
        XCTAssertEqual(description("description: 'it''s here'"), "it's here")
        let windows = NativeSkillDocument("\u{FEFF}---\r\nname: a\r\ndescription: b\r\n---\r\nOne\r\nTwo\r\n")
        XCTAssertEqual([windows.name, windows.description, windows.instructions], ["a", "b", "One\r\nTwo"])
        XCTAssertEqual(NativeSkillDocument("Just text\n").instructions, "Just text")
        XCTAssertEqual(NativeSkillDocument("---\nname: a\nno end").instructions, "---\nname: a\nno end")
        XCTAssertEqual(NativeSkillDocument("").instructions, "")
        XCTAssertEqual(NativeSkillDocument("---\nname: a\n---").name, "a")
    }

    func testHiddenCharactersAreShown() {
        XCTAssertEqual(NativeSkillHiddenText.revealed("Plain text,\r\n\tcafé 日本 😀").count, 0)
        let shown = NativeSkillHiddenText.revealed("a\u{200B}b\u{202E}c\u{E0041}d\u{FE0F}e\u{A0}f\u{1B}g")
        XCTAssertEqual(shown.text, "a⟦U+200B⟧b⟦U+202E⟧c⟦U+E0041⟧d⟦U+FE0F⟧e⟦U+00A0⟧f⟦U+001B⟧g")
        XCTAssertEqual(shown.count, 6)
    }

    func testTheBuiltInSkillIsValidAndItsNameIsReserved() throws {
        let creator = NativeSkill.creator(isOn: true)
        XCTAssertEqual(NativeSkillCatalog.textProblems(creator), [])
        XCTAssertEqual(creator.use, .picked)
        var catalog = NativeSkillCatalog(owner: LocalProfileID())
        XCTAssertThrowsError(try catalog.save(skill("create-skill"))) { XCTAssertEqual($0 as? NativeSkillCatalog.Problem, .nameReserved) }
        XCTAssertThrowsError(try catalog.save(creator)) { XCTAssertEqual($0 as? NativeSkillCatalog.Problem, .nameReserved) }
        // One the user had before Fusion used the name still works and can be edited.
        var old = NativeSkillCatalog(owner: LocalProfileID(), copying: [.init(name: "create-skill", description: "Mine", instructions: "i")])
        try old.validate()
        var mine = old.skills[0]; mine.description = "Still mine"
        try old.save(mine)
        XCTAssertEqual(old.skills.map(\.description), ["Still mine"])
        XCTAssertFalse(old.skills[0].isBuiltIn)
        // The example the model is shown must itself be a draft Fusion accepts.
        let example = creator.instructions.components(separatedBy: "`````")[1].dropFirst(NativeSkill.draftLanguage.count + 1)
        let draft = NativeSkill(draft: String(example))
        XCTAssertEqual(draft.name, "release-notes")
        XCTAssertEqual(NativeSkillCatalog.textProblems(draft), [])
        XCTAssertEqual(draft.source, .created)
        XCTAssertEqual(draft.use, .picked)
    }
}
