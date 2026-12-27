import Darwin
import Foundation
import FusionCore

/// Reads a skill folder or a SKILL.md for review, and writes a skill to a folder.
/// Only the text of SKILL.md is ever read. Links are never followed and nothing is run.
enum NativeSkillFiles {
    static let fileName = "SKILL.md"
    static let maximumFileBytes = 262_144
    private static let shownFiles = 100
    private static let visitedFiles = 5_000

    enum Problem: Error, Equatable, LocalizedError {
        case notASkill, link, notAFile, tooLarge, notText, empty, unreadable, folderExists(String), notWritten

        var errorDescription: String? {
            switch self {
            case .notASkill: "Choose a skill folder or its SKILL.md file. This folder has no SKILL.md."
            case .link: "This is a link to another file. Choose the real skill folder or SKILL.md file."
            case .notAFile: "SKILL.md is not a file here. Choose another skill folder."
            case .tooLarge: "This skill is too long. Its instructions can have up to 40,000 characters."
            case .notText: "This SKILL.md is not plain UTF-8 text, so it was not imported."
            case .empty: "This SKILL.md has no instructions."
            case .unreadable: "Fusion could not read this skill. Check that you can open the file."
            case .folderExists(let name): "This place already has “\(name)”. Nothing was changed. Choose another folder."
            case .notWritten: "The skill could not be exported. Check that you can save files in this folder."
            }
        }
    }

    struct Import: Identifiable, Equatable, Sendable {
        let id = UUID()
        /// Off, and used only when picked. The user can change both later.
        let skill: NativeSkill
        /// The whole file, plus decoded metadata when it contains hidden text.
        let shownText: String
        /// Count in the name, description and instructions that would be imported.
        let hiddenCount: Int
        /// Values in the file that Fusion does not use, such as "allowed-tools".
        let ignoredKeys: [String]
        /// Other files of the folder. None of them is copied.
        let leftOut: [String]
        let hasMoreLeftOut: Bool
        let selectedFile: Bool
        /// Files the text speaks of that are not copied.
        let mentioned: [String]
    }

    static func read(_ url: URL) throws -> Import {
        let chosen = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard chosen >= 0 else { throw errno == ELOOP ? Problem.link : Problem.unreadable }
        defer { close(chosen) }
        var status = stat()
        guard fstat(chosen, &status) == 0 else { throw Problem.unreadable }
        let isFolder = status.st_mode & S_IFMT == S_IFDIR
        let data: Data
        if isFolder {
            let file = openat(chosen, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else {
                throw switch errno { case ELOOP: Problem.link; case ENOENT: Problem.notASkill; default: Problem.unreadable }
            }
            defer { close(file) }
            data = try contents(file)
        } else {
            guard url.lastPathComponent.lowercased() == fileName.lowercased() else { throw Problem.notASkill }
            data = try contents(chosen)
        }
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else { throw Problem.notText }

        let document = NativeSkillDocument(text)
        guard !document.instructions.isEmpty else { throw Problem.empty }
        guard document.instructions.utf16.count <= NativeSkillCatalog.instructionLimit else { throw Problem.tooLarge }
        let folderName = (isFolder ? url : url.deletingLastPathComponent()).lastPathComponent.lowercased()
        let name = document.name.isEmpty && NativeSkillCatalog.isValidName(folderName) ? folderName : document.name
        let shownName = NativeSkillHiddenText.revealed(name)
        let shownDescription = NativeSkillHiddenText.revealed(document.description)
        let shownInstructions = NativeSkillHiddenText.revealed(document.instructions)
        var decoded: [String] = []
        if shownName.count > 0 { decoded.append("Name: " + shownName.text) }
        if shownDescription.count > 0 { decoded.append("When to use it: " + shownDescription.text) }
        let rawText = NativeSkillHiddenText.revealed(text).text
        let shownText = decoded.isEmpty ? rawText : "Decoded fields\n" + decoded.joined(separator: "\n") + "\n\nSKILL.md\n" + rawText
        let others = isFolder ? otherFiles(url) : (files: [], hasMore: false)
        return Import(
            skill: NativeSkill(name: name, description: document.description, instructions: document.instructions,
                               isOn: false, source: .imported),
            shownText: shownText, hiddenCount: shownName.count + shownDescription.count + shownInstructions.count,
            ignoredKeys: document.ignoredKeys, leftOut: others.files, hasMoreLeftOut: others.hasMore, selectedFile: !isFolder,
            mentioned: mentioned(in: document.instructions, files: others.files))
    }

    private static func contents(_ file: Int32) throws -> Data {
        var status = stat()
        guard fstat(file, &status) == 0 else { throw Problem.unreadable }
        guard status.st_mode & S_IFMT == S_IFREG else { throw Problem.notAFile }
        guard status.st_size <= maximumFileBytes else { throw Problem.tooLarge }
        do {
            // One byte more than allowed, in case the file grows while it is read.
            let data = try FileHandle(fileDescriptor: file, closeOnDealloc: false).read(upToCount: maximumFileBytes + 1) ?? Data()
            guard data.count <= maximumFileBytes else { throw Problem.tooLarge }
            return data
        } catch let problem as Problem { throw problem } catch { throw Problem.unreadable }
    }

    /// Names only. A link is listed and never opened.
    private static func otherFiles(_ folder: URL) -> (files: [String], hasMore: Bool) {
        guard let entries = FileManager.default.enumerator(atPath: folder.path) else { return ([], false) }
        var files: [String] = [], visited = 0
        while let path = entries.nextObject() as? String {
            visited += 1
            guard visited <= visitedFiles else { return (files.sorted(), true) }
            guard entries.fileAttributes?[.type] as? FileAttributeType != .typeDirectory,
                  path.lowercased() != fileName.lowercased(), !path.hasSuffix(".DS_Store") else { continue }
            guard files.count < shownFiles else { return (files.sorted(), true) }
            files.append(path)
        }
        return (files.sorted(), false)
    }

    /// Paths named in the instructions can be shown without opening their parent or checking whether they exist.
    private static func mentioned(in text: String, files: [String]) -> [String] {
        var found = Set(files.filter { text.contains($0) })
        let patterns = [
            #"(?<![A-Za-z0-9_./-])(?:\./)?((?:scripts|references|assets|agents|templates|examples)/[A-Za-z0-9_./-]*[A-Za-z0-9_-])"#,
            #"(?<![A-Za-z0-9_./-])(?:\./)?([A-Za-z0-9_][A-Za-z0-9_./-]*\.(?i:py|sh|bash|zsh|fish|ps1|rb|pl|js|mjs|cjs|ts|tsx|lua|go|swift|rs|sql|md|txt|csv|json|jsonl|toml|yaml|yml|xml|css|html|pdf|png|jpe?g|svg))(?![A-Za-z0-9_/-]|\.[A-Za-z0-9_-])"#,
        ]
        for pattern in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let range = Range(match.range(at: 1), in: text) { found.insert(String(text[range])) }
            }
        }
        return found.sorted()
    }

    /// SKILL.md with the name, the description and the instructions. It names no Project and holds no Fusion id.
    static func text(of skill: NativeSkill) -> String {
        "---\nname: \(skill.name)\ndescription: \(quoted(skill.description))\n---\n\n\(skill.instructions)\n"
    }

    private static func quoted(_ text: String) -> String {
        text.unicodeScalars.reduce(into: "\"") { result, scalar in
            switch scalar {
            case "\"", "\\": result += "\\" + String(scalar)
            case "\n": result += "\\n"
            case "\t": result += "\\t"
            case "\r": result += "\\r"
            case _ where NativeSkillHiddenText.isHidden(scalar): result += String(format: "\\U%08X", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        } + "\""
    }

    /// Writes `<name>/SKILL.md` into the folder. Anything that is already there stays as it is.
    static func export(_ skill: NativeSkill, to folder: URL) throws -> URL {
        // A valid name has no slash or dot, so it cannot lead out of the folder.
        guard NativeSkillCatalog.isValidName(skill.name) else { throw Problem.notWritten }
        let parent = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw Problem.notWritten }
        defer { close(parent) }
        guard mkdirat(parent, skill.name, 0o755) == 0 else {
            throw errno == EEXIST ? Problem.folderExists(skill.name) : Problem.notWritten
        }
        let made = openat(parent, skill.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard made >= 0 else { throw Problem.notWritten }
        defer { close(made) }
        let file = openat(made, fileName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        do {
            guard file >= 0 else { throw Problem.notWritten }
            defer { close(file) }
            try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: Data(text(of: skill).utf8))
        } catch {
            // Only what this export made. A folder that holds anything else is not removed.
            if file >= 0 { unlinkat(made, fileName, 0) }
            unlinkat(parent, skill.name, AT_REMOVEDIR)
            throw Problem.notWritten
        }
        return folder.appendingPathComponent(skill.name, isDirectory: true)
    }
}
