import SwiftUI

/// This action reaches a user-level daemon and can leave an image or service
/// behind after Fusion returns. The shared approval tier decides if it needs a
/// concrete Allow or Deny sheet.
struct NativeAgentExternalActionReviewView: View {
    let review: NativeAgentDockerActionReview
    let resolve: (Bool) -> Void
    let stop: () -> Void

    private var title: String {
        switch review.kind {
        case .build: "Allow Docker image build?"
        case .run: "Allow Docker service?"
        default: "Allow Docker command?"
        }
    }

    private var effect: String {
        if review.kind == .direct, review.arguments.dropFirst().first == "prune" {
            return switch review.arguments.first {
            case "volume":
                "Deletes unused volume data across Docker projects. Stopping the client cannot undo deletions Docker accepted."
            case "network":
                "Deletes unused networks across Docker projects. Stopping the client cannot undo deletions Docker accepted."
            default:
                review.arguments.contains("--volumes")
                    ? "Deletes unused volume data, stopped containers, unused images, networks and build cache across Docker projects."
                    : "Deletes stopped containers, unused images, networks and build cache across Docker projects."
            }
        }
        return switch review.kind {
        case .build:
            "Builds the image \(review.image) from the inspected project context. Docker may download base images."
        case .run:
            if let hostPort = review.hostPort, let containerPort = review.containerPort {
                "Starts a Fusion-managed container for \(review.image) and publishes \(review.hostAddress ?? "all host interfaces"):\(hostPort) to container port \(containerPort)."
            } else {
                "Starts a Fusion-managed container for \(review.image)."
            }
        default:
            "Runs this exact command once against the local Docker Desktop daemon."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(title, systemImage: "shippingbox")
                .font(.title2.weight(.semibold))
            Text("This uses Docker Desktop outside Fusion’s offline command sandbox. Stop cancels the client. Containers keep running.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Label(effect, systemImage: review.kind == .build ? "shippingbox" : "network")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Label(review.workingDirectory == "." ? "Project folder" : review.workingDirectory, systemImage: "folder")
                    .textSelection(.enabled)
                Spacer()
                Text("Timeout: \(review.timeoutSeconds) seconds").foregroundStyle(.secondary)
            }
            .font(.callout)
            NativeAgentReviewText(text: review.command, accessibilityTitle: "Exact external Docker action")
                .frame(minHeight: 140, idealHeight: 190)
            Text(review.approvalReason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Stop Response", systemImage: "stop.fill", action: stop)
                    .accessibilityIdentifier("agentExternalReview.stopResponse")
                Button("Deny") { resolve(false) }.keyboardShortcut(.cancelAction)
                Button("Approve") { resolve(true) }.keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("agentExternalReview.allow")
            }
        }
        .padding(24)
        .frame(minWidth: 600, idealWidth: 720, minHeight: 410)
        .interactiveDismissDisabled()
    }
}
