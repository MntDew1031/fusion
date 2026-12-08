import SwiftUI

/// Identifies persistence for display only. It never grants file access.
enum ProjectFileOrigin: Equatable {
    case thisMac
    case browserImport
    case hosted
    case ssh(String)
    case container(String)

    var title: String {
        switch self {
        case .thisMac: "This Mac"
        case .browserImport: "Browser import"
        case .hosted: "Hosted"
        case .ssh(let name): "SSH · \(name)"
        case .container(let target): "Container · \(target)"
        }
    }

    var icon: String {
        switch self {
        case .thisMac: "internaldrive"
        case .browserImport: "doc.on.doc"
        case .hosted: "cloud"
        case .ssh: "network"
        case .container: "shippingbox"
        }
    }

    var detail: String {
        switch self {
        case .thisMac:
            "Files stay in your approved folder. Fusion keeps settings, bookmarks and checkpoint copies in Application Support."
        case .browserImport:
            "Editable page-text snapshot. Save creates a separate file on this Mac. Edits never write back to the page."
        case .hosted:
            "Hosted project data is stored on your Fusion server."
        case .ssh:
            "Saved files and checkpoints stay on the SSH host. Unsaved drafts may be kept privately on this Mac."
        case .container:
            "Saved files and checkpoints stay in the container’s approved folder. Unsaved drafts may be kept privately on this Mac."
        }
    }
}

struct ProjectFileOriginLabel: View {
    let origin: ProjectFileOrigin
    var showsDetail: Bool

    init(_ origin: ProjectFileOrigin, showsDetail: Bool = false) {
        self.origin = origin
        self.showsDetail = showsDetail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(origin.title, systemImage: origin.icon)
                .fontWeight(.medium)
            if showsDetail {
                Text(origin.detail).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(origin.detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(origin.title)
        .accessibilityValue(origin.detail)
        .accessibilityIdentifier("project.fileOrigin")
    }
}
