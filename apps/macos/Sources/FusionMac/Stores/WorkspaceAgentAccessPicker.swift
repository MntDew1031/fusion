import AppKit

/// NSOpenPanel treats its message as sizing input. Keep that message short and
/// put the complete permission disclosure in an explicitly bounded accessory.
@MainActor
enum WorkspaceAgentAccessPicker {
    static let accessoryWidth: CGFloat = 360

    static func configure(
        _ panel: NSOpenPanel,
        projectName: String,
        allowEditing: Bool,
        allowCommands: Bool,
        approvalMode: NativeAgentApprovalMode = .askForApproval,
        remembersAgentReading: Bool = false
    ) {
        panel.title = "Allow Agent Access"
        panel.message = "Select the currently open project folder."
        panel.prompt = "Allow Access"
        panel.accessoryView = makeAccessory(projectName: projectName, allowEditing: allowEditing,
                                            allowCommands: allowCommands, approvalMode: approvalMode,
                                            remembersAgentReading: remembersAgentReading)
        panel.isAccessoryViewDisclosed = true
    }

    static func configureOutsideEdit(_ panel: NSOpenPanel, folder: URL, paths: [String], operation: String, reason: String) {
        panel.title = "Allow Editing"
        panel.message = "Select the requested folder to allow this edit once."
        panel.prompt = "Allow Editing"
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.directoryURL = folder
        let action = switch operation {
        case "createFile": "Create file"
        case "createDirectory": "Create folder"
        case "movePath": "Move file"
        default: "Edit file"
        }
        let title = NSTextField(labelWithString: action)
        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        let targets = paths.map { path in
            let label = NSTextField(labelWithString: path)
            label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            label.lineBreakMode = .byTruncatingMiddle
            label.toolTip = path
            label.setAccessibilityLabel(path)
            return label
        }
        let explanation = NSTextField(wrappingLabelWithString: reason)
        explanation.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        panel.accessoryView = makeAccessory(labels: [title] + targets + [explanation])
        panel.isAccessoryViewDisclosed = true
    }

    static func disclosure(
        allowEditing: Bool,
        allowCommands: Bool,
        approvalMode: NativeAgentApprovalMode = .askForApproval,
        remembersAgentReading: Bool = false
    ) -> String {
        var parts = ["Fusion can search and read text in this folder and send relevant content to the selected model."]
        if allowEditing {
            parts.append(approvalMode == .askForApproval
                ? "Fusion shows a review before applying each proposed file change, including moving a file or folder to Trash. Nothing moves before you apply it."
                : "The agent can edit, create, move, or rename project files without per-action approval.")
        }
        if allowCommands {
            switch approvalMode {
            case .fullAccess:
                parts.append("Supported offline commands can create, modify, or delete project files without per-command approval.")
            case .askForApproval:
                parts.append("Fusion first runs supported offline commands with the project read-only. Commands that only read run without a question. If one attempts a project write, Fusion stops it and asks before running that exact command once with write access.")
            case .approveForMe:
                parts.append("Supported offline commands can create, modify, or delete project files. Ordinary commands can run without per-command approval. Fusion asks before other commands run.")
            }
            switch approvalMode {
            case .fullAccess:
                parts.append("Fusion can also build project images and start limited port-mapped Docker containers through your local Docker daemon without another approval. A running container can keep its selected local port open until it stops.")
            case .askForApproval, .approveForMe:
                parts.append("Fusion can request limited Docker builds or port-mapped containers through your local Docker daemon. Fusion asks before each external Docker action runs.")
            }
        }
        if approvalMode == .fullAccess, allowEditing || allowCommands {
            parts.append("Full Access changes prompts only; project, macOS, tool, and provider limits still apply.")
        }
        if remembersAgentReading {
            parts.append("Fusion remembers agent read access for this saved project. If the chat is attached to it, Fusion can reopen the permissions granted here when you return.")
        } else {
            parts.append("Access ends when you disconnect, change projects, or close this window.")
        }
        // This appears inside an NSOpenPanel accessory. One visual paragraph
        // keeps the full consent notice readable without pushing the panel's
        // native Allow button below the compact-window layout.
        return parts.joined(separator: "\n")
    }

    static func makeAccessory(
        projectName: String,
        allowEditing: Bool,
        allowCommands: Bool,
        approvalMode: NativeAgentApprovalMode = .askForApproval,
        remembersAgentReading: Bool = false
    ) -> NSView {
        let project = NSTextField(labelWithString: "Project: " + projectName)
        project.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        project.lineBreakMode = .byTruncatingMiddle
        project.maximumNumberOfLines = 1
        // The visual line is bounded even for an unusually long project name;
        // the native accessibility value and tooltip retain the complete name.
        project.toolTip = projectName

        let rights = NSTextField(wrappingLabelWithString: disclosure(
            allowEditing: allowEditing,
            allowCommands: allowCommands,
            approvalMode: approvalMode,
            remembersAgentReading: remembersAgentReading
        ))
        rights.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        rights.preferredMaxLayoutWidth = accessoryWidth
        rights.maximumNumberOfLines = 0
        rights.lineBreakMode = .byWordWrapping
        rights.isSelectable = true

        return makeAccessory(labels: [project, rights])
    }

    private static func makeAccessory(labels: [NSTextField]) -> NSView {
        let stack = NSStackView(views: labels)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        for label in labels {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.widthAnchor.constraint(equalToConstant: accessoryWidth).isActive = true
        }
        stack.widthAnchor.constraint(equalToConstant: accessoryWidth).isActive = true
        let height = ceil(stack.fittingSize.height)
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: accessoryWidth, height: height))
        stack.translatesAutoresizingMaskIntoConstraints = false
        accessory.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: accessory.leadingAnchor),
            stack.topAnchor.constraint(equalTo: accessory.topAnchor),
        ])
        accessory.layoutSubtreeIfNeeded()
        return accessory
    }
}
