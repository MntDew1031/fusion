import Foundation
import CryptoKit
import Darwin

/// Metadata-only root checks, plus descriptor-pinned proof of legacy chat retirement.
enum PrivateRootGuard {
    typealias F = GuardFS
#if FUSION_UPDATER_FIXTURES
    // Compiled only into the standalone disposable-fixture probe, never the app helper.
    static var fixtureRetiredIdentity: ((String, GuardIdentity) -> GuardIdentity)?
    static var fixtureBeforeRename: (() throws -> Void)?
    static var fixtureBeforeComplete: (() throws -> Void)?
#endif
    static let roots = ["chats", "presentation", "projects", "source-saving", "local-worker/tasks", "local-worker/tasks-v2", "device-profile.json", "chatgpt-registration/registrations.json", "accounts.json"]
    static let optional: Set<String> = ["projects", "source-saving", "local-worker/tasks-v2", "accounts.json"]
    static let scopedRoots = PairedUpdateBackup.roots
    static let scopedOptional = PairedUpdateBackup.optional
    static let citation = PairedUpdateBackup.citation
    static let retiredPattern = "chats-legacy-[0-9]+-[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}"

    static func count(_ path: String) throws -> Int {
        let s = try F.statPath(path)
        try F.check(s.st_uid == getuid(), "private root has another owner: \(path.guardName)")
        if F.file(s) { return 1 }
        try F.check(F.dir(s), "private root contains an unexpected entry: \(path.guardName)")
        return try F.names(path).reduce(1) { try $0 + count(path.guardJoin($1)) }
    }
    static func rootCount(_ path: String, _ root: String) throws -> Int {
        let s = try F.statPath(path)
        try F.check(root.hasSuffix(".json") ? F.file(s) : F.dir(s), "private root is not a \(root.hasSuffix(".json") ? "file" : "directory"): \(root)")
        return try count(path)
    }
    static func checkParents(_ path: String, _ boundary: String) throws {
        var parent = path.guardParent
        while parent != boundary {
            try F.check(!parent.isEmpty && parent != "/", "untrusted directory path")
            if F.exists(parent) { try F.requireDirectory(parent) }; parent = parent.guardParent
        }
        try F.requireDirectory(boundary)
    }
    static func livePath(_ home: String, _ root: String) -> String {
        home.guardJoin(root == "chatgpt-registration/registrations.json" ? "Library/Application Support/Fusion/Subscriptions/ChatGPT/registrations.json" : "Library/Application Support/com.obsidian-raven.fusion.mac.dev/" + root)
    }
    static func selectPrior(_ backups: String, _ build: Int) throws -> String? {
        try F.requireDirectory(backups)
        let pairs = try F.earlierPairs(backups, build, nil).filter { !$0.scoped && $0.build < build }
        guard let first = pairs.first else { return nil }
        try F.check(pairs.filter { $0.date == first.date }.count == 1, "ambiguous newest earlier paired backup")
        try F.requireDirectory(first.path); return first.path
    }
    static func knownScopedBaseline(_ receipt: [String: Any]) -> Bool {
        guard let baseline = receipt["separateGuardBaseline"] as? String else { return false }
        return baseline == "earlier full paired backup when present" || baseline == "most recent earlier full paired backup"
    }

    static func scopedReceipt(_ paired: String, _ backups: String) throws -> (receipt: [String: Any], info: stat, absent: Set<String>, citations: [String]) {
        try F.requireDirectory(backups)
        try F.requireDirectory(paired)
        let backupInfo = try F.statPath(paired)
        try F.check(F.mode(backupInfo) == 0o700 && backupInfo.st_dev == F.statPath(backups).st_dev, "scoped paired backup is not a private directory on the backup volume")
        let receipt = try F.verifiedReceipt(paired, F.validation(true))
        guard F.bool(receipt["opaquePreferenceBackup"], true), F.bool(receipt["preferenceValuesParsed"], false),
              F.equal(receipt["excludedProtectedRoots"], ["subscriptions", "account metadata"]), knownScopedBaseline(receipt),
              let absent = receipt["privateRootsAbsent"] as? [String], Set(absent).count == absent.count,
              Set(absent).isSubset(of: scopedOptional), !(absent.contains("chats") && absent.contains("chats-v2")) else {
            throw GuardFailure("scoped backup has a malformed preservation receipt")
        }
        let citations = try F.names(paired).filter { F.match(citation, $0) != nil }.sorted()
        return (receipt, backupInfo, Set(absent), citations)
    }

    static func verifyScopedTotals(_ receipt: [String: Any], _ absent: Set<String>, _ citations: [String], _ entries: Int) throws {
        let roots = scopedRoots.count + citations.count - absent.count
        let activeChats = ["chats", "chats-v2"].filter { !absent.contains($0) }.count
        try F.check(F.integer(receipt["privateRootCount"]) == Int64(roots) && F.integer(receipt["privateEntryCount"]) == Int64(entries) && F.integer(receipt["locksHeld"]) == Int64(2 + 2 * activeChats + citations.count), "scoped backup metadata differs from its receipt")
    }

    static func verifyEarlierScope(_ paired: String, _ backups: String) throws {
        let (receipt, info, absent, citations) = try scopedReceipt(paired, backups)
        var entries = 0
        for root in scopedRoots + citations {
            let copy = paired.guardJoin(root)
            try checkParents(copy, paired)
            if absent.contains(root) {
                try F.check(!F.exists(copy), "\(root) contradicts the earlier scoped backup absence inventory")
            } else {
                do { entries += try PairedUpdateBackup.privateEntryCount(copy, directory: !root.hasSuffix(".json")) }
                catch { throw GuardFailure("\(root) missing or unsafe in the earlier scoped backup") }
            }
        }
        do { try verifyScopedTotals(receipt, absent, citations, entries) }
        catch { throw GuardFailure("earlier scoped backup metadata differs from its receipt") }
        try F.check(absent.contains("chats-v2") || recordedChatInode(receipt) != nil, "earlier scoped backup has no valid chat identity")
        try F.check(try F.equal(F.verifiedReceipt(paired, F.validation(true)), receipt) && F.id(F.statPath(paired)) == F.id(info), "earlier scoped backup changed during verification")
    }

    static func verifyCurrentScope(_ home: String, _ backups: String, _ build: Int, _ paired: String?) throws {
        guard let paired, paired.guardParent == backups,
              F.match("scoped-preinstall-\(build)-[0-9]{8}T[0-9]{6}Z", paired.guardName) != nil else {
            throw GuardFailure("a verified current scoped backup for this build is required")
        }
        let (receipt, backupInfo, absent, citations) = try scopedReceipt(paired, backups)
        let support = livePath(home, "chats").guardParent
        try F.check(try F.names(support).filter { F.match(citation, $0) != nil }.sorted() == citations, "citation roots differ from the current scoped backup")
        var entries = 0
        for root in scopedRoots + citations {
            let live = livePath(home, root), copy = paired.guardJoin(root)
            try checkParents(live, home); try checkParents(copy, paired)
            if absent.contains(root) {
                try F.check(!F.exists(live) && !F.exists(copy), "\(root) contradicts the current scoped backup absence inventory")
                continue
            }
            try F.check(F.exists(live), "\(root) disappeared from the current scoped profile")
            try F.check(F.exists(copy), "\(root) missing from the current scoped backup")
            do { entries += try PairedUpdateBackup.verifyPrivateCopy(live, copy, directory: !root.hasSuffix(".json")) }
            catch { throw GuardFailure("\(root) differs from the current scoped backup") }
        }
        if !absent.contains("chats-v2") {
            let live = try privateChatDirectory(livePath(home, "chats-v2")), copy = try privateChatDirectory(paired.guardJoin("chats-v2"))
            try F.check(recordedChatInode(receipt) == Int64(live.st_ino) && live.st_dev == copy.st_dev && copy.st_dev == backupInfo.st_dev, "chats-v2 identity differs from the current scoped backup")
        }
        let preferences = home.guardJoin("Library/Preferences/com.obsidian-raven.fusion.mac.app.plist")
        let copiedPreferences = paired.guardJoin("preferences/production-preferences.plist")
        do { _ = try PairedUpdateBackup.verifyPrivateCopy(preferences, copiedPreferences, directory: false, preference: true) }
        catch { throw GuardFailure("preferences differ from the current scoped backup") }
        try verifyScopedTotals(receipt, absent, citations, entries)
        try F.check(try F.equal(F.verifiedReceipt(paired, F.validation(true)), receipt) && F.id(F.statPath(paired)) == F.id(backupInfo), "current scoped backup changed during verification")
        F.output("Private-root baseline: \(paired)")
        F.output("Private-root scoped entries verified: \(entries)")
    }
    static func recordedChatInode(_ receipt: [String: Any]) -> Int64? {
        let inode = F.integer(receipt["chatV2SourceInode"])
        if receipt["chatV2SourceInode"] != nil && (inode == nil || inode! <= 0) { return nil }
        guard let legacy = receipt["chatV2SourceIdentity"] else { return inode }
        guard let parts = legacy as? [Any], parts.count == 2, F.integer(parts[0]) != nil, let old = F.integer(parts[1]), old > 0, inode == nil || inode == old else { return nil }
        return old
    }
    static func privateChatDirectory(_ path: String) throws -> stat {
        if F.exists(path) { let s = try F.statPath(path); if F.dir(s) && s.st_uid == getuid() && F.mode(s) == 0o700 { return s } }
        throw GuardFailure("expected private chats-v2 directory")
    }
    static func chatInventory(_ path: String) throws -> [String: Any] {
        let s = try F.statPath(path)
        try F.check(s.st_uid == getuid(), "chats-v2 contains an entry owned by another user")
        if F.file(s) && s.st_nlink == 1 && F.mode(s) == 0o600 { return ["file": [s.st_size, Int64(s.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(s.st_mtimespec.tv_nsec)]] }
        if F.dir(s) && F.mode(s) == 0o700 {
            var children: [String: Any] = [:]
            for name in try F.names(path) { children[name] = try chatInventory(path.guardJoin(name)) }
            return ["directory": children]
        }
        throw GuardFailure("chats-v2 contains an unsafe entry")
    }
    static func stamp(_ s: stat) -> [Int64] { [Int64(s.st_dev), Int64(s.st_ino), Int64(s.st_mode), s.st_size, Int64(s.st_uid), Int64(s.st_nlink), Int64(s.st_mtimespec.tv_sec), Int64(s.st_mtimespec.tv_nsec), Int64(s.st_ctimespec.tv_sec), Int64(s.st_ctimespec.tv_nsec)] }
    // Match Python json.dumps(ensure_ascii=True, separators=(',', ':')) exactly.
    static func asciiJSON(_ string: String) -> String {
        var result = "\""
        for unit in string.utf16 {
            switch unit {
            case 34: result += "\\\""
            case 92: result += "\\\\"
            case 8: result += "\\b"
            case 9: result += "\\t"
            case 10: result += "\\n"
            case 12: result += "\\f"
            case 13: result += "\\r"
            case 0..<32, 127...65535: result += String(format: "\\u%04x", unit)
            default: result.append(Character(UnicodeScalar(unit)!))
            }
        }
        return result + "\""
    }
    static func fingerprint(_ path: String) throws -> (GuardIdentity, String) {
        var digest = SHA256()
        func visit(_ fd: Int32, _ relative: String, _ initial: stat) throws {
            try F.check(initial.st_uid == getuid(), "legacy chats contains an entry owned by another user")
            var row = "[" + asciiJSON(relative)
            if F.dir(initial) { row += ",\"directory\",\(F.mode(initial)),\(initial.st_size)]" }
            else if F.file(initial) && initial.st_nlink == 1 {
                var fileDigest = SHA256(), buffer = [UInt8](repeating: 0, count: 1024 * 1024)
                while true {
                    let n = Darwin.read(fd, &buffer, buffer.count)
                    if n < 0 { if errno == EINTR { continue }; throw GuardSystemFailure(relative) }
                    if n == 0 { break }; fileDigest.update(data: Data(buffer.prefix(n)))
                }
                let hash = fileDigest.finalize().map { String(format: "%02x", $0) }.joined()
                row += ",\"file\",\(F.mode(initial)),\(initial.st_size),\"\(hash)\"]"
            } else { throw GuardFailure("legacy chats contains a symlink or special file") }
            digest.update(data: Data((row + "\n").utf8))
            if F.dir(initial) {
                // Python sorts Unicode scalar values; UTF-8 byte order has the same order.
                for name in try F.names(fd).sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                    let before = try F.statAt(fd, name)
                    let kind: Int32
                    if F.dir(before) { kind = O_DIRECTORY } else if F.file(before) { kind = O_NONBLOCK } else { throw GuardFailure("legacy chats contains a symlink or special file") }
                    let child = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | kind)
                    if child < 0 { throw GuardSystemFailure(name) }; defer { close(child) }
                    try F.check(stamp(before) == stamp(F.statFD(child)), "legacy chats changed during hashing")
                    try visit(child, relative + "/" + name, before)
                    try F.check(stamp(before) == stamp(F.statAt(fd, name)), "legacy chats changed during hashing")
                }
            }
            try F.check(stamp(initial) == stamp(F.statFD(fd)), "legacy chats changed during hashing")
        }
        do {
            return try F.directory(path) { fd in
                let s = try F.statFD(fd); try visit(fd, ".", s)
                try F.check(stamp(s) == stamp(F.statPath(path)), "legacy chats changed during hashing")
                return (F.id(s), digest.finalize().map { String(format: "%02x", $0) }.joined())
            }
        } catch is GuardSystemFailure { throw GuardFailure("legacy chats tree cannot be opened safely for hashing") }
    }
    static func portableProof(_ raw: Any?) -> [String: Any]? {
        guard var proof = raw as? [String: Any] else { return nil }; proof.removeValue(forKey: "device")
        guard Set(proof.keys) == ["inode", "treeSHA256", "comparedBackup"], let inode = F.integer(proof["inode"]), inode > 0,
              let hash = proof["treeSHA256"] as? String, F.match("[a-f0-9]{64}", hash) != nil,
              let backup = proof["comparedBackup"] as? String, F.match(F.pairedPattern, backup) != nil else { return nil }
        return proof
    }
    static func retiredFingerprint(_ path: String, _ backups: String) throws -> (GuardIdentity, String) {
        var result = try fingerprint(path)
#if FUSION_UPDATER_FIXTURES
        if let hook = fixtureRetiredIdentity { result.0 = hook(path, result.0) }
#endif
        try F.check(result.0.device == F.statPath(backups).st_dev, "legacy chats tree is outside the backup volume")
        return result
    }
    static func legacyContentProof(_ support: String, _ backups: String, _ build: Int, _ paired: String?) throws -> [String: Any] {
        let names = try F.names(support).filter { $0.hasPrefix("chats-legacy-") }
        try F.check(names.count == 1 && F.match(retiredPattern, names[0]) != nil, "expected exactly one retired legacy chats directory")
        let retired = support.guardJoin(names[0]); var matching: [GuardPair] = []; var recorded: [String: Any]?
        for pair in try F.earlierPairs(backups, build, paired) {
            if let first = matching.first, pair.date < first.date, recorded != nil { break }
            try F.requireDirectory(pair.path)
            if (matching.isEmpty || pair.date == matching[0].date) && F.exists(pair.path.guardJoin("chats")) {
                _ = try F.verifiedReceipt(pair.path, F.validation(pair.scoped)); matching.append(pair)
            }
            if pair.scoped && recorded == nil && F.exists(pair.path.guardJoin("VERIFIED.json")) {
                let receipt = try F.verifiedReceipt(pair.path, F.validation(pair.scoped))
                if let raw = receipt["legacyChats"] { recorded = portableProof(raw); try F.check(recorded != nil, "earlier legacy chats proof is malformed") }
            }
        }
        try F.check(matching.count == 1, "expected one newest paired backup containing legacy chats")
        let baseline = matching[0].path; let (ids, digest) = try retiredFingerprint(retired, backups)
        if let recorded = recorded {
            try F.check(Int64(ids.inode) == F.integer(recorded["inode"]), "previously verified legacy chats directory identity changed")
            try F.check(digest == recorded["treeSHA256"] as? String, "previously verified legacy chats tree changed")
        }
        let expected = try fingerprint(baseline.guardJoin("chats"))
        try F.check(digest == expected.1, "legacy chats tree differs from the newest paired backup")
        try F.check(!F.exists(support.guardJoin("chats")) && F.id(F.statPath(retired)) == ids, "legacy chats directory changed during verification")
        return ["inode": ids.inode, "treeSHA256": digest, "comparedBackup": baseline.guardName]
    }
    static func replaceReceipt(_ paired: String, _ ids: GuardIdentity, _ receipt: [String: Any], _ updated: [String: Any]) throws {
        try F.directory(paired) { fd in
            try F.check(F.id(F.statFD(fd)) == ids && F.equal(F.receipt(fd), receipt), "current paired backup changed during verification")
            var data = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]); data.append(10)
            let temporary = ".verified-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let output = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            if output < 0 { throw GuardSystemFailure(temporary) }
            defer { unlinkat(fd, temporary, 0) }
            do { try F.write(output, data); try F.sync(output); close(output) } catch { close(output); throw error }
            try F.check(F.id(F.statPath(paired)) == ids && F.equal(F.receipt(fd), receipt), "current paired backup changed during verification")
            if renameat(fd, temporary, fd, "VERIFIED.json") != 0 { throw GuardSystemFailure("VERIFIED.json") }
            try F.sync(fd)
        }
    }
    static func recordProof(_ paired: String, _ ids: GuardIdentity, _ receipt: [String: Any], _ proof: [String: Any]) throws {
        let stored = receipt["legacyChats"] ?? proof
        try F.check(F.equal(portableProof(stored), proof), "this paired backup already records different legacy chats proof")
        var updated = receipt; updated["legacyChats"] = stored; try replaceReceipt(paired, ids, receipt, updated)
    }
    static func verifiedBeforeGuard(_ path: String, _ receipt: [String: Any]) throws -> Bool {
        let required: Set<String> = ["backup", "status", "privateRootCount", "privateEntryCount", "privateRootsAbsent", "privateValidation", "locksHeld", "excludedProtectedRoots", "separateGuardBaseline", "opaquePreferenceBackup", "preferenceValuesParsed"]
        if Set(receipt.keys).subtracting(["chatV2SourceInode", "chatV2SourceIdentity"]) != required || recordedChatInode(receipt) == nil { return false }
        let names = try F.names(path)
        guard F.bool(receipt["opaquePreferenceBackup"], true), F.bool(receipt["preferenceValuesParsed"], false), F.equal(receipt["excludedProtectedRoots"], ["subscriptions", "account metadata"]), knownScopedBaseline(receipt), let absent = receipt["privateRootsAbsent"] as? [String], Set(absent).count == absent.count, Set(absent).isSubset(of: scopedOptional), absent.contains("chats"), !absent.contains("chats-v2"), !names.contains(where: { $0.hasPrefix("chats-legacy-") }) else { throw GuardFailure("stopped scoped backup has a malformed preservation receipt") }
        let citations = names.filter { F.match(citation, $0) != nil }; var present: [Int] = []
        for name in scopedRoots + citations {
            let root = path.guardJoin(name); try checkParents(root, path)
            if absent.contains(name) { try F.check(!F.exists(root), "stopped scoped backup contradicts its absence inventory") }
            else { present.append(try rootCount(root, name)) }
        }
        let expected = ["privateRootCount": present.count, "privateEntryCount": present.reduce(0, +), "locksHeld": 4 + citations.count]
        try F.check(expected.allSatisfy { F.integer(receipt[$0.key]) == Int64($0.value) }, "stopped scoped backup metadata differs from its receipt")
        return true
    }
    static func newestScopedReceipt(_ backups: String, _ build: Int, _ paired: String, skipUnfinished: Bool = false) throws -> [String: Any] {
        let candidates = try F.earlierPairs(backups, build, paired).filter { $0.scoped }
        for (i, pair) in candidates.enumerated() {
            try F.check(i + 1 >= candidates.count || candidates[i + 1].date != pair.date, "ambiguous newest earlier scoped backup")
            let receipt = try F.verifiedReceipt(pair.path, F.validation(true))
            if try skipUnfinished && verifiedBeforeGuard(pair.path, receipt) { continue }; return receipt
        }
        throw GuardFailure("no earlier scoped legacy chats proof")
    }
    static func retirementProof(_ receipt: [String: Any], _ backups: String) throws -> ([String: Any], [String: Any]) {
        guard let retired = (receipt["legacyChatsRetired"] ?? receipt["legacyChatsRetirementPending"]) as? [String: Any], Set(retired.keys) == ["name", "treeSHA256", "backup"], let name = retired["name"] as? String, F.match(retiredPattern, name) != nil, let backup = retired["backup"] as? String, F.match("scoped-preinstall-[0-9]+-[0-9]{8}T[0-9]{6}Z", backup) != nil, let proof = portableProof(receipt["legacyChats"]), F.equal(retired["treeSHA256"], proof["treeSHA256"]) else { throw GuardFailure("legacy chats retirement proof is malformed") }
        let source = backups.guardJoin(backup), sourceReceipt = try F.verifiedReceipt(backups.guardJoin(backup), F.validation(true))
        try F.check(F.equal(portableProof(sourceReceipt["legacyChats"]), proof) && F.equal(sourceReceipt["legacyChatsRetired"] ?? sourceReceipt["legacyChatsRetirementPending"], retired), "legacy chats retirement backup receipt differs")
        if receipt["legacyChatsRetired"] != nil { try F.check(F.equal(sourceReceipt["legacyChatsRetired"], retired), "legacy chats retirement is not complete in its backup") }
        let (ids, digest) = try retiredFingerprint(source.guardJoin(name), backups)
        try F.check(digest == retired["treeSHA256"] as? String && Int64(ids.inode) == F.integer(proof["inode"]), "retired legacy chats backup changed")
        let baseline = proof["comparedBackup"] as! String
        _ = try F.verifiedReceipt(backups.guardJoin(baseline), F.validation(baseline.hasPrefix("scoped-")))
        try F.check(fingerprint(backups.guardJoin(baseline).guardJoin("chats")).1 == digest, "legacy chats tree differs from the newest paired backup")
        return (retired, proof)
    }
    static func sameLegacyTree(_ a: Any?, _ b: Any?) -> Bool {
        guard let a = portableProof(a), let b = portableProof(b) else { return false }
        return F.equal(a["inode"], b["inode"]) && F.equal(a["treeSHA256"], b["treeSHA256"])
    }
    static func completeRetirement(_ paired: String, _ ids: GuardIdentity, _ receipt: [String: Any], _ retired: [String: Any], _ proof: [String: Any]) throws {
        let stored = receipt["legacyChats"] ?? proof
        try F.check(F.equal(portableProof(stored), proof), "this paired backup already records different legacy chats proof")
        var updated = receipt; updated["legacyChats"] = stored; updated["legacyChatsRetired"] = retired; updated.removeValue(forKey: "legacyChatsRetirementPending")
        try replaceReceipt(paired, ids, receipt, updated)
    }
    static func retireLegacy(_ support: String, _ backups: String, _ build: Int, _ paired: String, _ ids: GuardIdentity, _ receipt: [String: Any], _ proof: [String: Any]) throws {
        let names = try F.names(support).filter { $0.hasPrefix("chats-legacy-") }
        try F.check(names.count == 1 && F.match(retiredPattern, names[0]) != nil, "expected exactly one retired legacy chats directory")
        let earlier = try newestScopedReceipt(backups, build, paired)
        try F.check(sameLegacyTree(earlier["legacyChats"], proof) && earlier["legacyChatsRetired"] == nil, "newest earlier scoped legacy chats proof differs")
        let retired: [String: Any] = ["name": names[0], "treeSHA256": proof["treeSHA256"]!, "backup": paired.guardName]
        var pendingProof = proof
        if let stored = receipt["legacyChats"] as? [String: Any], let device = stored["device"] { pendingProof["device"] = device }
        var pending = receipt; pending["legacyChats"] = pendingProof; pending["legacyChatsRetirementPending"] = retired
        if let existing = receipt["legacyChatsRetirementPending"] { try F.check(F.equal(existing, retired), "pending legacy chats retirement differs") }
        try F.directory(support) { live in try F.directory(paired) { backup in
            try F.check(F.id(F.statFD(backup)) == ids && F.statFD(live).st_dev == F.statFD(backup).st_dev, "legacy retirement requires the same verified backup volume")
            try F.check(!F.exists(paired.guardJoin(names[0])), "legacy retirement backup destination already exists")
            try replaceReceipt(paired, ids, receipt, pending)
            let (treeIDs, digest) = try retiredFingerprint(support.guardJoin(names[0]), backups)
            try F.check(Int64(treeIDs.inode) == F.integer(proof["inode"]) && digest == proof["treeSHA256"] as? String, "legacy chats changed before retirement")
#if FUSION_UPDATER_FIXTURES
            try fixtureBeforeRename?()
#endif
            if renameatx_np(live, names[0], backup, names[0], UInt32(RENAME_EXCL)) != 0 { throw GuardSystemFailure(names[0]) }
            try F.sync(backup); try F.sync(live)
            let after = try fingerprint(paired.guardJoin(names[0]))
            try F.check(after.0 == treeIDs && after.1 == digest, "legacy chats changed during retirement; pending backup retained")
        } }
#if FUSION_UPDATER_FIXTURES
        try fixtureBeforeComplete?()
#endif
        try completeRetirement(paired, ids, pending, retired, proof)
        F.output("Removed live legacy directory (retained in paired backup): \(support.guardJoin(names[0]))")
    }
    struct RenameProof { let identity: GuardIdentity; let receipt: [String: Any]; let proof: [String: Any]; let retired: [String: Any]? }
    static func verifyChatsRename(_ support: String, _ backups: String, _ build: Int, _ paired: String?) throws -> RenameProof {
        let active = support.guardJoin("chats-v2"), current = try F.id(privateChatDirectory(support.guardJoin("chats-v2")))
        guard let paired = paired, paired.guardParent == backups, F.match("scoped-preinstall-\(build)-[0-9]{8}T[0-9]{6}Z", paired.guardName) != nil else { throw GuardFailure("a verified paired backup for this build is required for chats-v2") }
        try F.requireDirectory(paired); let info = try F.statPath(paired)
        try F.check(F.mode(info) == 0o700, "current paired backup is not private")
        let receipt = try F.verifiedReceipt(paired, F.validation(true)), copy = try F.id(privateChatDirectory(paired.guardJoin("chats-v2")))
        try F.check(recordedChatInode(receipt) == Int64(current.inode) && current.device == copy.device && copy.device == info.st_dev && info.st_dev == F.statPath(backups).st_dev && copy != current && F.equal(chatInventory(active), chatInventory(paired.guardJoin("chats-v2"))) && F.id(privateChatDirectory(active)) == current && F.id(privateChatDirectory(paired.guardJoin("chats-v2"))) == copy, "chats-v2 differs from the current paired backup")
        let legacy = try F.names(support).filter { $0.hasPrefix("chats-legacy-") }
        if legacy.isEmpty {
            let local = receipt["legacyChatsRetired"] ?? receipt["legacyChatsRetirementPending"]
            let localRecorded = receipt["legacyChatsRetired"] != nil || receipt["legacyChatsRetirementPending"] != nil
            try F.check(!localRecorded || local is [String: Any], "legacy chats retirement proof is malformed")
            let samePair = localRecorded && (local as? [String: Any])?["backup"] as? String == paired.guardName
            try F.check(receipt["legacyChatsRetirementPending"] == nil || samePair, "pending retirement belongs to a different installation")
            let earlier = try newestScopedReceipt(backups, build, paired, skipUnfinished: !samePair)
            let sourceReceipt: [String: Any]
            if samePair {
                try F.check(receipt["legacyChats"] is [String: Any] && sameLegacyTree(earlier["legacyChats"], receipt["legacyChats"]), "newest earlier scoped legacy chats proof differs")
                sourceReceipt = receipt
            } else {
                sourceReceipt = earlier
                try F.check(earlier["legacyChatsRetired"] != nil, "newest earlier scoped receipt has no legacy chats retirement")
                if localRecorded { try F.check(F.equal(local, earlier["legacyChatsRetired"]), "current retirement differs from newest earlier scoped receipt") }
            }
            let (retired, proof) = try retirementProof(sourceReceipt, backups)
            let baselines = try F.earlierPairs(backups, build, paired).filter { F.exists($0.path.guardJoin("chats")) }
            try F.check(!baselines.isEmpty && (baselines.count < 2 || baselines[0].date != baselines[1].date), "expected one newest paired backup containing legacy chats")
            let baseline = baselines[0]
            _ = try F.verifiedReceipt(baseline.path, F.validation(baseline.scoped))
            try F.check(fingerprint(baseline.path.guardJoin("chats")).1 == proof["treeSHA256"] as? String, "legacy chats tree differs from the newest paired backup")
            return RenameProof(identity: F.id(info), receipt: receipt, proof: proof, retired: retired)
        }
        try F.check(receipt["legacyChatsRetired"] == nil, "legacy chats reappeared after retirement")
        return RenameProof(identity: F.id(info), receipt: receipt, proof: try legacyContentProof(support, backups, build, paired), retired: nil)
    }
    static func guardRoots(_ home: String, _ backups: String, _ build: Int, _ paired: String?, _ retire: Bool) throws {
        guard let prior = try selectPrior(backups, build) else {
            let support = livePath(home, "chats").guardParent
            try F.check(!F.names(support).contains { $0.hasPrefix("chats-legacy-") }, "legacy chats require an earlier full backup")
            let earlierScoped = try F.earlierPairs(backups, build, paired).filter { $0.scoped }
            if let first = earlierScoped.first {
                try F.check(earlierScoped.dropFirst().first?.date != first.date, "ambiguous newest earlier scoped backup")
                try verifyEarlierScope(first.path, backups)
            }
            try verifyCurrentScope(home, backups, build, paired)
            return
        }
        F.output("Private-root baseline: \(prior)")
        let receipt = try F.verifiedReceipt(prior, F.validation(false))
        guard let absent = receipt["privateRootsAbsent"] as? [String], Set(absent).count == absent.count, Set(absent).isSubset(of: optional) else { throw GuardFailure("invalid prior private-root absence inventory") }
        var previous: [String: Int] = [:]
        for root in roots {
            let path = prior.guardJoin(root); try checkParents(path, prior)
            if absent.contains(root) { try F.check(!F.exists(path), "prior absent root exists: \(root)") }
            else { try F.check(F.exists(path), "prior root missing: \(root)"); previous[root] = try rootCount(path, root) }
        }
        try F.check(F.equal(receipt["privateRootCount"], previous.count) && F.equal(receipt["privateEntryCount"], previous.values.reduce(0, +)), "prior paired backup metadata does not match its verified receipt")
        var compared: [String] = [], renameProof: RenameProof?
        for root in roots {
            let path = livePath(home, root); try checkParents(path, home)
            if !F.exists(path) {
                if root == "chats", let old = previous[root] {
                    do { renameProof = try verifyChatsRename(path.guardParent, backups, build, paired) }
                    catch let error as GuardFailure { throw GuardFailure("chats disappeared (prior \(old)): \(error)") }
                    compared += ["verified legacy chats \(renameProof!.retired == nil ? "rename" : "retirement")", "chats-v2 matches current paired backup"]; continue
                }
                if let old = previous[root] { throw GuardFailure("\(root) disappeared (prior \(old))") }
                compared.append("\(root) absent/absent"); continue
            }
            let current = try rootCount(path, root)
            if let old = previous[root], current * 2 < old { throw GuardFailure("\(root) shrank from \(old) to \(current) entries") }
            compared.append("\(root) \(current)/\(previous[root].map(String.init) ?? "absent")")
        }
        if let proof = renameProof, let paired = paired {
            if let retired = proof.retired {
                if proof.receipt["legacyChatsRetirementPending"] != nil { try F.directory(livePath(home, "chats").guardParent) { try F.sync($0) } }
                try completeRetirement(paired, proof.identity, proof.receipt, retired, proof.proof)
            } else if retire { try retireLegacy(livePath(home, "chats").guardParent, backups, build, paired, proof.identity, proof.receipt, proof.proof) }
            else { try recordProof(paired, proof.identity, proof.receipt, proof.proof) }
        }
        for row in compared { F.output("Private-root entries: \(row)") }
    }
    static func run(_ args: [String]) throws -> Int32 {
        do {
            let parsed = try F.arguments(args, values: ["--home", "--backups", "--build", "--paired-backup"], flags: ["--retire-legacy", "--check-scoped"])
            guard let rawHome = parsed["--home"], let rawBackups = parsed["--backups"], let build = parsed["--build"].flatMap(Int.init), rawHome.hasPrefix("/"), rawBackups.hasPrefix("/"), build > 0 else { throw GuardFailure("home, backup root, and build must be absolute and valid") }
            let home = F.normalized(rawHome), backups = F.normalized(rawBackups), paired = parsed["--paired-backup"].map(F.normalized)
            if parsed["--check-scoped"] != nil {
                try verifyCurrentScope(home, backups, build, paired)
            } else {
                try guardRoots(home, backups, build, paired, parsed["--retire-legacy"] != nil)
            }
            return 0
        } catch { F.error("Private-root install guard refused: \(error)"); return 1 }
    }
}
