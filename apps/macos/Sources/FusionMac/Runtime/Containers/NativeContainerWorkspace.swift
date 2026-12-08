import Foundation

enum NativeContainerError: Error, LocalizedError, Equatable {
    case invalidSelection, invalidRoot, unavailable, invalidResponse, imageMismatch, identityChanged
    case stopped, unsafeContainer, remoteContextUnsupported, identityRecheckFailed, cancelled, timeout, releaseUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidSelection: "Choose valid context, namespace, pod and container names."
        case .invalidRoot: "Enter an absolute container folder path with no dot or empty components."
        case .unavailable: "The container command is unavailable or the selected container cannot be reached."
        case .invalidResponse: "The container command returned an invalid or incomplete response."
        case .imageMismatch: "The container image does not match Fusion’s pinned helper release. Local drafts are kept."
        case .identityChanged: "The selected container or pod has changed. Add it again to approve its identity. Local drafts are kept."
        case .stopped: "The selected helper container is not running. Local drafts are kept."
        case .unsafeContainer: "The helper requires its pinned non-root user, a read-only root filesystem, dropped capabilities and protected helper paths."
        case .remoteContextUnsupported: "Only local Docker Unix-socket contexts are supported in this release."
        case .identityRecheckFailed: "Fusion could not verify the Kubernetes pod after starting exec. Local drafts are kept."
        case .cancelled: "Container verification was cancelled."
        case .timeout: "Container verification timed out."
        case .releaseUnavailable: "The bundled container helper pins are unavailable."
        }
    }
}

struct NativeContainerWorkspace: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable { case docker, kubernetes }
    var id = UUID()
    var kind: Kind
    var context: String
    var namespace: String? = nil
    var pod: String? = nil
    var container: String
    var root: String
    var boundEndpoint: String? = nil
    var boundContainerID: String? = nil
    var boundPodUID: String? = nil

    var scopeLabel: String {
        switch kind {
        case .docker: "Docker · \(context) · \(container)"
        case .kubernetes: "Kubernetes · \(context) · \(namespace ?? "")/\(pod ?? "") · \(container)"
        }
    }

    func validate() throws {
        guard Self.validContext(context), Self.validName(container, docker: kind == .docker) else {
            throw NativeContainerError.invalidSelection
        }
        guard NativeSSHHelperWire.validRoot(root) else { throw NativeContainerError.invalidRoot }
        switch kind {
        case .docker:
            guard namespace == nil, pod == nil, boundPodUID == nil,
                  boundContainerID.map(Self.validDockerID) ?? true else { throw NativeContainerError.invalidSelection }
        case .kubernetes:
            guard let namespace, let pod, Self.validName(namespace), Self.validPod(pod), boundEndpoint == nil,
                  boundPodUID.map(Self.validUID) ?? true,
                  boundContainerID.map(Self.validRuntimeID) ?? true else { throw NativeContainerError.invalidSelection }
        }
    }

    static func validContext(_ value: String) -> Bool {
        ascii(value, limit: 253, first: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
              rest: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.@:/-")
    }

    static func validName(_ value: String, docker: Bool = false) -> Bool {
        let letters = docker ? "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" : "abcdefghijklmnopqrstuvwxyz0123456789"
        return ascii(value, limit: docker ? 128 : 63, first: letters, rest: letters + (docker ? "_.-" : "-")) &&
            (docker || value.last.map { letters.contains($0) } == true)
    }

    static func validPod(_ value: String) -> Bool {
        value.utf8.count <= 253 && value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { validName(String($0)) }
    }

    static func validDigest(_ value: String) -> Bool {
        value.hasPrefix("sha256:") && validDockerID(String(value.dropFirst(7)))
    }
    static func validDockerID(_ value: String) -> Bool { value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    static func validUID(_ value: String) -> Bool { UUID(uuidString: value) != nil }
    static func validRuntimeID(_ value: String) -> Bool {
        let parts = value.components(separatedBy: "://")
        return parts.count == 2 && ["containerd", "cri-o", "docker"].contains(parts[0]) && validDockerID(parts[1])
    }
    private static func ascii(_ value: String, limit: Int, first: String, rest: String) -> Bool {
        !value.isEmpty && value.utf8.count <= limit && value.first.map { first.contains($0) } == true &&
            value.allSatisfy { rest.contains($0) }
    }
}

struct NativeContainerImagePins: Decodable, Sendable {
    struct Artifact: Decodable, Sendable { let manifestDigest: String; let configDigest: String }
    let version: String
    let image: String
    let indexDigest: String
    let artifacts: [String: Artifact]

    static func load(directory: URL?) throws -> Self {
        do {
            guard let directory else { throw NativeContainerError.releaseUnavailable }
            let url = directory.appendingPathComponent("container-pins.json")
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink == false,
                  let size = info.fileSize, (1...4096).contains(size) else { throw NativeContainerError.releaseUnavailable }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: 4097), data.count <= 4096 else { throw NativeContainerError.releaseUnavailable }
            let pins = try JSONDecoder().decode(Self.self, from: data)
            try pins.validate()
            return pins
        } catch { throw NativeContainerError.releaseUnavailable }
    }

    func validate() throws {
        guard version == NativeSSHHelperPin.version, !image.isEmpty, image.utf8.count <= 512,
              !image.contains(where: { $0.isWhitespace || $0 == "@" }), NativeContainerWorkspace.validDigest(indexDigest),
              Set(artifacts.keys) == Set(NativeSSHHelperArchitecture.allCases.map(\.rawValue)),
              artifacts.values.allSatisfy({ NativeContainerWorkspace.validDigest($0.configDigest) && NativeContainerWorkspace.validDigest($0.manifestDigest) }),
              Set(artifacts.values.map(\.configDigest)).count == 2,
              Set(artifacts.values.map(\.manifestDigest)).count == 2 else { throw NativeContainerError.releaseUnavailable }
    }

    func architecture(configDigest: String? = nil, runtimeDigest: String? = nil) throws -> NativeSSHHelperArchitecture {
        try validate()
        guard let match = NativeSSHHelperArchitecture.allCases.first(where: {
            guard let pin = artifacts[$0.rawValue] else { return false }
            return configDigest.map { $0 == pin.configDigest } ?? (runtimeDigest == pin.manifestDigest)
        }) else { throw NativeContainerError.imageMismatch }
        return match
    }
}
