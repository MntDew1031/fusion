import Foundation
import Darwin

enum InstallerRetention {
    typealias F = GuardFS
    struct Removal { let parent: String; let name: String; let identity: GuardIdentity }
    struct Candidate { let pair: GuardPair; let identity: GuardIdentity }
    struct Stage { let nanos: Int64; let name: String; let identity: GuardIdentity; let bundle: Bool }
    static func ownedDirectory(_ info: stat) throws { try F.check(F.dir(info) && info.st_uid == getuid(), "retention requires an owned real directory") }
    static func removeTree(_ parent: Int32, _ name: String, _ expected: GuardIdentity,
                           validateEntry: ((String, stat) throws -> Void)? = nil,
                           relativePath: String = "") throws {
        let before = try F.statAt(parent, name); try ownedDirectory(before)
        if !relativePath.isEmpty { try validateEntry?(relativePath, before) }
        try F.check(before.st_dev == F.statFD(parent).st_dev, "retention refuses to cross onto another volume")
        try F.check(F.id(before) == expected, "retention directory identity changed")
        let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if child < 0 { throw GuardSystemFailure(name) }; defer { close(child) }
        try F.check(F.id(F.statFD(child)) == expected, "retention directory changed while opening")
        for leaf in try F.names(child) {
            let info = try F.statAt(child, leaf)
            try F.check(info.st_uid == getuid(), "retention entry belongs to another owner")
            let relative = relativePath.isEmpty ? leaf : relativePath + "/" + leaf
            try validateEntry?(relative, info)
            if F.dir(info) {
                try removeTree(child, leaf, F.id(info), validateEntry: validateEntry, relativePath: relative)
            } else if F.file(info) || F.link(info) {
                let current = try F.statAt(child, leaf)
                try F.check(F.id(current) == F.id(info), "retention entry identity changed before removal")
                try validateEntry?(relative, current)
                if unlinkat(child, leaf, 0) != 0 { throw GuardSystemFailure(leaf) }
            }
            else { throw GuardFailure("retention entry is a special file") }
        }
        let current = try F.statAt(parent, name)
        try F.check(F.id(current) == expected, "retention directory changed before removal")
        if !relativePath.isEmpty { try validateEntry?(relativePath, current) }
        if unlinkat(parent, name, AT_REMOVEDIR) != 0 { throw GuardSystemFailure(name) }
        try F.sync(parent)
    }
    static func sorted(_ rows: [Candidate]) -> [Candidate] { rows.sorted { $0.pair.date == $1.pair.date ? $0.pair.path > $1.pair.path : $0.pair.date > $1.pair.date } }
    static func backupRemovals(_ backups: String, _ build: Int, _ paired: String?) throws -> [Removal] {
        if !F.exists(backups) { return [] }
        return try F.directory(backups) { directory in
            try ownedDirectory(F.statFD(directory))
            var candidates: [Candidate] = [], named: [Candidate] = [], chatNamed: [Candidate] = [], receipts: [String: [String: Any]] = [:]
            for name in try F.names(directory) {
                guard let pair = F.pair(backups.guardJoin(name)), pair.build <= build else { continue }
                let info = try F.statAt(directory, name), row = Candidate(pair: pair, identity: F.id(info)); named.append(row)
                if !F.dir(info) || info.st_uid != getuid() { continue }
                do {
                    if try F.directory(pair.path, { try F.names($0).contains("chats") }) { chatNamed.append(row) }
                    receipts[name] = try F.verifiedReceipt(pair.path, F.validation(pair.scoped))
                } catch { F.output("Retained unverified installer backup: \(pair.path)"); continue }
                candidates.append(row)
            }
            var required: [String] = []
            for eligible in [named.filter { !$0.pair.scoped }, named.filter { !$0.pair.scoped && $0.pair.build < build }, named.filter { $0.pair.scoped && paired != nil && $0.pair.path.guardName != paired?.guardName }, chatNamed] {
                if let newest = eligible.map({ $0.pair.date }).max() { required += eligible.filter { $0.pair.date == newest }.map { $0.pair.path.guardName } }
            }
            try F.check(required.allSatisfy { receipts[$0] != nil }, "retention requires a verified newest guard baseline")
            let full = sorted(candidates.filter { !$0.pair.scoped }), scoped = sorted(candidates.filter { $0.pair.scoped })
            var keep = Set((Array(full.prefix(1)) + Array(scoped.prefix(3))).map { $0.pair.path.guardName })
            keep.formUnion(full.filter { $0.pair.build < build }.prefix(1).map { $0.pair.path.guardName })
            keep.formUnion(sorted(candidates.filter { F.exists($0.pair.path.guardJoin("chats")) }).prefix(1).map { $0.pair.path.guardName })
            if let paired = paired {
                try F.check(paired.guardParent == backups && receipts[paired.guardName] != nil, "retention paired backup is not verified")
                keep.insert(paired.guardName)
            }
            var pending = Array(keep)
            while let name = pending.popLast() {
                let receipt = receipts[name]!
                for (field, key) in [("legacyChats", "comparedBackup"), ("legacyChatsRetired", "backup"), ("legacyChatsRetirementPending", "backup")] {
                    guard let raw = receipt[field] else { continue }
                    guard let proof = raw as? [String: Any], let reference = proof[key] as? String, receipts[reference] != nil else { throw GuardFailure("retention proof references an unavailable backup") }
                    if keep.insert(reference).inserted { pending.append(reference) }
                }
            }
            return candidates.filter { !keep.contains($0.pair.path.guardName) }.map { Removal(parent: backups, name: $0.pair.path.guardName, identity: $0.identity) }
        }
    }
    static func stageRemovals(_ applications: String, _ displaced: String?) throws -> [Removal] {
        try F.directory(applications) { directory in
            var stages: [Stage] = []
            for name in try F.names(directory) {
                if F.match("\\.fusion-install\\.[A-Za-z0-9]{6}", name) == nil { continue }
                let info = try F.statAt(directory, name)
                if !F.dir(info) || info.st_uid != getuid() { continue }
                let path = applications.guardJoin(name)
                if try F.directory(path, { Set(try F.names($0)) != ["payload.noindex"] }) { continue }
                let contents: Set<String>? = try F.directory(path.guardJoin("payload.noindex")) { payload in
                    let contents = Set(try F.names(payload))
                    if !contents.isEmpty && contents != ["Fusion.app"] { return nil }
                    if !contents.isEmpty { try ownedDirectory(F.statAt(payload, "Fusion.app")) }
                    return contents
                }
                guard let contents = contents else { continue }
                stages.append(Stage(nanos: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec), name: name, identity: F.id(info), bundle: !contents.isEmpty))
            }
            let bundles = stages.filter { $0.bundle }.sorted { $0.nanos == $1.nanos ? $0.name > $1.name : $0.nanos > $1.nanos }
            var keep = Set(bundles.prefix(1).map { $0.name })
            if let displaced = displaced {
                try F.check(displaced.guardParent == applications && bundles.contains { $0.name == displaced.guardName }, "displaced app retention path is not an installer stage")
                keep = [displaced.guardName]
            }
            return stages.filter { !keep.contains($0.name) }.map { Removal(parent: applications, name: $0.name, identity: $0.identity) }
        }
    }
    static func prune(_ applications: String, _ backups: String, _ build: Int, _ displaced: String?, _ paired: String?) throws {
        // Finish validation of the complete plan before the first deletion.
        let removals = try backupRemovals(backups, build, paired) + stageRemovals(applications, displaced)
        for removal in removals {
            try F.directory(removal.parent) { try removeTree($0, removal.name, removal.identity) }
            F.output("Removed installer-owned path: \(removal.parent.guardJoin(removal.name))")
        }
    }
    static func run(_ args: [String]) throws -> Int32 {
        do {
            let parsed = try F.arguments(args, values: ["--applications", "--backups", "--build", "--displaced", "--paired-backup"])
            guard let applications = parsed["--applications"], let backups = parsed["--backups"], let build = parsed["--build"].flatMap(Int.init), build > 0 else { throw GuardFailure("invalid retention build") }
            try prune(F.normalized(applications), F.normalized(backups), build, parsed["--displaced"].map(F.normalized), parsed["--paired-backup"].map(F.normalized)); return 0
        } catch { F.error("Installer retention refused: \(error)"); return 1 }
    }
}
