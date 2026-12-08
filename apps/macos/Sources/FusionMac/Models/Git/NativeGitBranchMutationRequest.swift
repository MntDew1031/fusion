import Foundation
import FusionCore

/// Exact user-selected local branch action. The operation reobserves HEAD and
/// refs under a fresh write lease; this request alone grants no authority.
struct NativeGitBranchMutationRequest: Equatable, Sendable {
    enum Action: Sendable { case create, switchTo }
    let action: Action
    let name: String
    let expectedHead: GitStatusSnapshot.Head
    let expectedBranch: Data?
    let targetOID: String?

    init?(action: Action, name: String, expectedHead: GitStatusSnapshot.Head,
          expectedBranch: Data?, targetOID: String? = nil) {
        guard Self.validName(name), case .commit(let head) = expectedHead,
              (try? NativeGitReadSandbox.objectID(head)) != nil,
              (action == .create && targetOID == nil || action == .switchTo && targetOID != nil),
              targetOID.map({ (try? NativeGitReadSandbox.objectID($0)) != nil }) ?? true else { return nil }
        self.action = action; self.name = name; self.expectedHead = expectedHead
        self.expectedBranch = expectedBranch; self.targetOID = targetOID
    }

    static func validName(_ value: String) -> Bool {
        // shortcut: actions accept conventional ASCII names; widen after byte-exact ref and UI acceptance tests.
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.count <= 240, bytes.first != 45, bytes.last != 46,
              bytes.last != 47, !value.contains(".."), !value.contains("//"), !value.contains("@{"),
              !value.hasSuffix(".lock") else { return false }
        let allowed: (UInt8) -> Bool = { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) ||
                [45, 46, 47, 95].contains(byte)
        }
        return bytes.allSatisfy(allowed) && value.split(separator: "/").allSatisfy {
            !$0.hasPrefix(".") && !$0.hasSuffix(".") && !$0.hasSuffix(".lock")
        }
    }
}
