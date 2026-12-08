#if FUSION_QA_PROFILE
import Foundation

actor NativeQAExtensionVault: NativeMCPCredentialVault {
    private var values: [UUID: (NativeMCPServer, String)] = [:]

    func load(for server: NativeMCPServer) async throws -> String? {
        guard let (saved, secret) = values[server.credentialRevision ?? server.id], saved.url == server.url,
              saved.authType == server.authType, saved.headerName == server.headerName else { return nil }
        return secret
    }

    func save(_ credential: String?, for server: NativeMCPServer) async throws {
        if let credential {
            guard NativeMCPValidation.credential(credential) else { throw NativeMCPError.invalidCredential }
            values[server.credentialRevision ?? server.id] = (server, credential)
        } else if try await load(for: server) != nil {
            values.removeValue(forKey: server.credentialRevision ?? server.id)
        }
    }
}
#endif
