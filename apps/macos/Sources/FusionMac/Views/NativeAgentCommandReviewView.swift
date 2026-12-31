import SwiftUI

struct NativeAgentCommandReviewView: View {
    let review: NativeAgentCommandReview
    let resolve: (Bool) -> Void
    let stop: () -> Void
    var isSavingDecision = false

    private var showsProjectWriteRetry: Bool {
        review.projectWriteDeniedBeforeApproval && review.gitCommitMessage == nil &&
        !review.initializesGitRepository && review.shellNetwork == nil && review.networkRequest == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if review.gitCommitMessage != nil {
                        Label("Review staged changes in Git", systemImage: "point.3.connected.trianglepath.dotted")
                            .font(.title2.weight(.semibold))
                        Text("This command will not run as a shell command. Open Git Changes to inspect the staged files and commit with Fusion’s separate Commit action.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if review.initializesGitRepository {
                        Label("Initialize Git repository", systemImage: "point.3.connected.trianglepath.dotted")
                            .font(.title2.weight(.semibold))
                        Text("Fusion will initialize a repository for this project after this exact review. It uses private staging and will not replace an existing Git path.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if let network = review.shellNetwork {
                        Label("Allow network access", systemImage: "network").font(.title2.weight(.semibold))
                        Text("Allow outbound network access for this one shell command. It can send project data to other computers. Project and scratch write limits still apply.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Text(network.reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if let request = review.networkRequest {
                        Label("Allow network request", systemImage: "network").font(.title2.weight(.semibold))
                        Text("Allow one \(request.method) request to this destination.")
                            .foregroundStyle(.secondary)
                        NativeAgentReviewText(text: request.destination, accessibilityTitle: "Complete network destination")
                            .frame(height: 52)
                        Text(request.riskReason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if review.projectDeletionDeniedBeforeApproval {
                        Label("Review a command that deletes files", systemImage: "terminal")
                            .font(.title2.weight(.semibold))
                        Text("Fusion stopped this command when it tried to remove a file. It may have made other changes before that. Fusion couldn’t save an undo copy for the deletion. Review the exact command before running it again.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if showsProjectWriteRetry {
                        Label("Run command with project write access", systemImage: "terminal")
                            .font(.title2.weight(.semibold))
                        Text("Fusion first ran this command with the project read-only. It tried to change project files, so Fusion stopped the command and everything it started. Run executes this exact command once with project write access. Decline leaves the project unchanged.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Label("Run project command", systemImage: "terminal").font(.title2.weight(.semibold))
                        Text("This command can create, change, or delete project files. Network access is disabled. Some build tools are unavailable in this command preview.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if !review.tabBlockers.isEmpty {
                        Text("Fusion will preserve edited drafts and close \(review.tabBlockers.count) affected source file \(review.tabBlockers.count == 1 ? "tab" : "tabs") before running this command. If a tab changes or its draft cannot be kept, the command will not start.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Project folder").font(.callout.weight(.semibold))
                        projectRootText.frame(height: 52)
                    }
                    HStack {
                        Label("Working directory: \(review.workingDirectory)", systemImage: "folder")
                            .textSelection(.enabled)
                        Spacer()
                        Text("Timeout: \(review.timeoutSeconds) seconds").foregroundStyle(.secondary)
                    }.font(.callout)
                    NativeAgentReviewText(text: review.command, accessibilityTitle: "Complete command to run", wrapsLines: true)
                        .frame(minHeight: 140, idealHeight: 220)
                    if let message = review.gitCommitMessage {
                        Text("Proposed commit message").font(.callout.weight(.semibold))
                        NativeAgentReviewText(text: message, accessibilityTitle: "Proposed commit message")
                            .frame(height: 64)
                    }
                    if let node = review.nodeRuntime {
                        Text(node.summary).font(.callout).textSelection(.enabled)
                        Text("One command only. Runtime identities are checked before and after execution, but replacement between checks cannot be excluded. No network, child commands or native addons.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        DisclosureGroup("Inspect effective arguments and \(node.imagePaths.count) runtime files") {
                            ScrollView {
                                Text((node.effectiveArguments + ["— Runtime read/map access —"] + node.imagePaths).joined(separator: "\n"))
                                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.frame(maxHeight: 160)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 280, idealHeight: 440, maxHeight: 580)
            HStack {
                Spacer()
                if isSavingDecision {
                    ProgressView().controlSize(.small)
                    Text("Saving decision…").font(.caption).foregroundStyle(.secondary)
                }
                Button("Stop Response", systemImage: "stop.fill", action: stop)
                    .help("Cancel this response without running the command")
                    .accessibilityIdentifier("agentReview.stopResponse")
                Button(showsProjectWriteRetry ? "Decline" : "Deny") { resolve(false) }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSavingDecision)
                    .help(showsProjectWriteRetry
                        ? "Decline this command's project write access and let the agent respond"
                        : "Deny this command and let the agent respond")
                    .accessibilityIdentifier(showsProjectWriteRetry ? "agentReview.declineCommandWrite" : "agentReview.denyCommand")
                Button(showsProjectWriteRetry ? "Run" :
                    review.gitCommitMessage != nil ? "Review staged changes in Git" :
                    review.tabBlockers.isEmpty ? "Allow" : "Close tabs and run") { resolve(true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSavingDecision)
                    .accessibilityIdentifier(showsProjectWriteRetry ? "agentReview.runCommandWrite" : "agentReview.allowCommand")
            }
        }
        .padding(24)
        .frame(minWidth: 560, idealWidth: 680, minHeight: 400)
        .interactiveDismissDisabled()
    }

    var projectRootText: NativeAgentReviewText {
        NativeAgentReviewText(text: review.projectRootPath, accessibilityTitle: "Complete project folder path")
    }
}
