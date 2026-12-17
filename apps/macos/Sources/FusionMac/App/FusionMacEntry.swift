import Darwin
import Foundation
import SwiftUI

/// The operator path is selected before SwiftUI constructs any app or store state.
@main @MainActor
enum FusionMacEntry {
    static func main() {
#if FUSION_CHATGPT_CATALOG_QA
        guard CommandLine.arguments.dropFirst().isEmpty else { Darwin.exit(EX_USAGE) }
        NativeChatGPTCatalogQAApp.main()
#elseif FUSION_QA_DEVICE_LINK
        guard CommandLine.arguments.dropFirst().isEmpty else { Darwin.exit(EX_USAGE) }
        _ = NativeQAProfile.configuration
        FusionMacApp.main()
#else
#if FUSION_VISUAL_QA_PROFILE
        NativeQAProfile.installVisualSandbox()
#elseif FUSION_CUSTOM_CATALOG_QA_PROFILE
        NativeCustomCatalogQA.installSandbox()
        guard CommandLine.arguments.dropFirst().isEmpty else { Darwin.exit(EX_USAGE) }
#endif
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == NativeVendorExec.switchName {
            Darwin.exit(NativeVendorExec.run(Array(arguments.dropFirst())))
        }
        if arguments.contains("--gateway-record") {
            guard arguments == ["--gateway-record"] else { Darwin.exit(EX_USAGE) }
            Darwin.exit(checkGateway())
        }
        // A misspelled or misplaced recovery switch must not open the normal UI.
        if arguments.contains(where: { $0.hasPrefix("--archive-") || $0.hasPrefix("--recovery") }) {
            Darwin.exit(EX_USAGE)
        }
        FusionMacApp.main()
#endif
    }

    private static func checkGateway() -> Int32 {
        // The bundled runtime sends the already scoped identifier through stdin.
        // Only the matching interface leaves this process.
        guard isatty(STDIN_FILENO) == 0,
              let data = try? FileHandle.standardInput.read(upToCount: 19),
              data.count == 18, data.last == 10,
              let text = String(data: data.dropLast(), encoding: .ascii),
              let expected = NativeGatewayMAC(rawValue: text), expected.rawValue == text,
              let record = NativeGatewayMACSource.currentRecord(), record.mac == expected
        else { return EX_UNAVAILABLE }
        do {
            try FileHandle.standardOutput.write(contentsOf: Data((record.interface + "\n").utf8))
            return EX_OK
        } catch { return EX_IOERR }
    }
}
