import Combine
import Foundation

@MainActor
final class NativeContainerWorkspaceStore: ObservableObject {
    struct Entry: Codable, Identifiable, Equatable {
        let workspace: NativeContainerWorkspace
        let architecture: String?
        var lastFile: String?
        var id: UUID { workspace.id }

        func validate() throws {
            try workspace.validate()
            guard workspace.boundContainerID != nil,
                  lastFile.map({ NativeSSHHelperWire.validRelative($0, allowEmpty: false) }) ?? true else {
                throw NativeContainerError.invalidSelection
            }
            switch workspace.kind {
            case .docker:
                guard workspace.boundEndpoint != nil, let architecture, NativeSSHHelperArchitecture(rawValue: architecture) != nil else {
                    throw NativeContainerError.invalidSelection
                }
            case .kubernetes:
                guard workspace.boundPodUID != nil,
                      architecture.map({ NativeSSHHelperArchitecture(rawValue: $0) != nil }) ?? (lastFile == nil) else {
                    throw NativeContainerError.invalidSelection
                }
            }
        }
    }

    static let shared = NativeContainerWorkspaceStore()

    @Published private(set) var entries: [Entry] = []
    private(set) var loadFailed = false
    private let directory: URL
    private let filename = "workspaces.json"

    init(directory: URL = NativeSSHPrivateStorage.applicationRoot.appendingPathComponent("ContainerWorkspaces")) {
        self.directory = directory
        do {
            let storage = try NativeSSHPrivateStorage(directory: directory)
            if let data = try storage.read(filename) {
                let persisted = try JSONDecoder().decode([Entry].self, from: data)
                guard persisted.count <= 32, Set(persisted.map(\.id)).count == persisted.count else {
                    throw NativeContainerError.invalidResponse
                }
                for entry in persisted { try entry.validate() }
                entries = persisted
            }
        } catch { loadFailed = true }
    }

    func add(_ workspace: NativeContainerWorkspace, architecture: NativeSSHHelperArchitecture?) throws {
        let entry = Entry(workspace: workspace, architecture: architecture?.rawValue, lastFile: nil)
        try entry.validate()
        guard entries.count < 32, !entries.contains(where: { $0.id == entry.id }) else {
            throw NativeSSHHelperError.limit
        }
        try save([entry] + entries)
    }

    func open(_ file: String, in id: UUID) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw NativeContainerError.identityChanged }
        var updated = entries
        updated[index].lastFile = file
        try updated[index].validate()
        try save(updated)
    }

    func approveArchitecture(_ architecture: NativeSSHHelperArchitecture, for workspace: NativeContainerWorkspace) throws {
        guard let index = entries.firstIndex(where: { $0.workspace == workspace && $0.architecture == nil }) else {
            throw NativeContainerError.identityChanged
        }
        var updated = entries
        updated[index] = Entry(workspace: workspace, architecture: architecture.rawValue, lastFile: nil)
        try updated[index].validate()
        try save(updated)
    }

    func remove(id: UUID) throws {
        try save(entries.filter { $0.id != id })
    }

    private func save(_ entries: [Entry]) throws {
        guard !loadFailed else { throw NativeSSHFailure.storageUnavailable }
        let storage = try NativeSSHPrivateStorage(directory: directory)
        try storage.write(try JSONEncoder().encode(entries), to: filename)
        self.entries = entries
    }
}
