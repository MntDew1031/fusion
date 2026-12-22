import SwiftUI

struct NativeRavenChatView<Controller: NativeRavenChatPresenting>: View {
    @Bindable var controller: Controller
    var onOpenSettings: (() -> Void)? = nil

    @Environment(\.fusionReduceMotion) private var reduceMotion
    @FocusState private var isComposerFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            if let error = controller.chatError {
                NativeDismissibleNoticeStrip(identity: "ravenError:\(error)", onDismiss: {
                    controller.dismissChatError()
                }) {
                    HStack(spacing: Spectrum.Space.md) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(Spectrum.warning)
                            .accessibilityHidden(true)
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(Spectrum.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if controller.lastStartExpiredPrompt != nil, controller.canSend {
                            Button("Send again") { controller.retryExpiredPrompt() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityIdentifier("raven.chat.retryExpired")
                        }
                    }
                    .padding(.horizontal, Spectrum.Space.lg)
                    .padding(.vertical, 10)
                    .background(Spectrum.raised)
                    .accessibilityIdentifier("raven.chat.error")
                }
            }

            if controller.messages.isEmpty && !controller.isThinking {
                emptyState
            } else {
                transcript
            }

            composer
                .padding(.horizontal, Spectrum.Space.lg)
                .padding(.top, Spectrum.Space.sm)
                .padding(.bottom, Spectrum.Space.lg)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Spectrum.canvas)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("raven.chat.root")
    }

    private var headerBar: some View {
        HStack(spacing: Spectrum.Space.sm) {
            RavenMark(size: 16)
            Text("Raven")
                .font(.system(size: Spectrum.TypeSize.body, weight: .semibold))
                .foregroundStyle(Spectrum.text)
            RavenStatusIndicator(status: controller.presenceStatus)

            Text(controller.statusText)
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
                .padding(.leading, 2)

            if controller.needsPairing, let onOpenSettings {
                Button("Open Settings", action: onOpenSettings)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            Spacer(minLength: 0)

            if controller.agentChoices.count > 1 ||
                (!controller.agentChoices.isEmpty && !controller.agentChoices.contains(where: { $0.id == controller.selectedAgentID })) {
                Menu {
                    ForEach(controller.agentChoices) { agent in
                        Button {
                            controller.selectAgent(agent.id)
                        } label: {
                            if agent.id == controller.selectedAgentID {
                                Label(agent.name, systemImage: "checkmark")
                            } else {
                                Text(agent.name)
                            }
                        }
                    }
                } label: {
                    Label(controller.agentChoices.first(where: { $0.id == controller.selectedAgentID })?.name ?? "Agent", systemImage: "person.crop.circle")
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .disabled(controller.isRunActive)
                .accessibilityIdentifier("raven.chat.agentPicker")
            }

            if controller.projects.count > 1 {
                Menu {
                    ForEach(controller.projects, id: \.id) { project in
                        Button {
                            controller.selectProject(project.id)
                        } label: {
                            if project.id == controller.selectedProjectID {
                                Label(project.name, systemImage: "checkmark")
                            } else {
                                Text(project.name)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(selectedProjectName ?? "Project")
                            .font(.system(size: Spectrum.TypeSize.small))
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .medium))
                    }
                    .foregroundStyle(Spectrum.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous)
                            .strokeBorder(Spectrum.separator, lineWidth: 0.5)
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .tint(Spectrum.secondary)
                .disabled(controller.isRunActive)
                .accessibilityIdentifier("raven.chat.projectPicker")
            } else if let name = selectedProjectName {
                Text(name)
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.secondary)
            }

            if !controller.messages.isEmpty && !controller.isRunActive {
                Button("New chat", systemImage: "square.and.pencil") {
                    controller.startNewChat()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(FusionInteractiveSurfaceButtonStyle(pressedScale: 0.94))
                .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                .foregroundStyle(Spectrum.secondary)
                .help("Start a new Raven conversation")
                .accessibilityIdentifier("raven.chat.newChat")
            }
        }
        .padding(.horizontal, Spectrum.Space.lg)
        .frame(height: Spectrum.Metric.header)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Spectrum.subtleSeparator).frame(height: 1)
        }
    }

    private var emptyState: some View {
        VStack(spacing: Spectrum.Space.md) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: Spectrum.Radius.xl, style: .continuous)
                    .fill(Spectrum.raised)
                    .overlay(
                        RoundedRectangle(cornerRadius: Spectrum.Radius.xl, style: .continuous)
                            .strokeBorder(Spectrum.separator, lineWidth: 0.5)
                    )
                RavenMark(size: 28)
            }
            .frame(width: 56, height: 56)

            Text("Raven")
                .font(.system(size: Spectrum.TypeSize.heading, weight: .semibold))
                .foregroundStyle(Spectrum.text)

            Text(controller.emptyStateText)
                .font(.callout)
                .foregroundStyle(Spectrum.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)

            if !controller.isLinked, let onOpenSettings {
                Button("Open Settings") { onOpenSettings() }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
                    .accessibilityIdentifier("raven.chat.openSettings")
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Spectrum.Space.xl)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Spectrum.Space.lg) {
                    ForEach(controller.messages) { message in
                        messageRow(message)
                            .id(message.id)
                            .fusionMessageArrival(shouldAnimate: true)
                    }

                    if controller.isThinking {
                        thinkingRow
                            .id("raven-thinking")
                            .transition(FusionMotion.messageArrival(reduceMotion: reduceMotion))
                    }
                }
                .frame(maxWidth: Spectrum.Metric.threadWidth, alignment: .leading)
                .padding(.horizontal, Spectrum.Space.xl)
                .padding(.vertical, Spectrum.Space.xl)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: controller.messages.count) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: controller.isThinking) { _, thinking in
                if thinking { scrollToBottom(proxy) }
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ message: NativeRavenController.Message) -> some View {
        switch message.kind {
        case .user:
            HStack {
                Spacer(minLength: 64)
                Text(message.text)
                    .font(.system(size: Spectrum.TypeSize.body))
                    .foregroundStyle(Spectrum.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.xl, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Spectrum.Radius.xl, style: .continuous)
                            .strokeBorder(Spectrum.separator, lineWidth: 0.5)
                    )
            }
            .accessibilityIdentifier("raven.message.\(message.id)")

        case .reply(let isStreaming):
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                ChatMessageContentView(source: message.text, isStreaming: isStreaming)
                if !isStreaming && !message.text.isEmpty {
                    HStack(spacing: Spectrum.Space.xs) {
                        ChatCopyMessageButton(content: message.text, isIconOnly: true)
                            .accessibilityIdentifier("raven.message.copy.\(message.id)")
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("raven.message.\(message.id)")

        case .approval(let approvalID, let deadline, let result):
            approvalCard(approvalID: approvalID, summary: message.text, deadline: deadline, result: result)

        case .status:
            Text(message.text)
                .font(.caption)
                .foregroundStyle(Spectrum.tertiary)
                .accessibilityIdentifier("raven.message.\(message.id)")
        }
    }

    private func approvalCard(approvalID: String, summary: String, deadline: Date, result: Bool?) -> some View {
        NativeRavenApprovalCard(controller: controller, approvalID: approvalID,
                                summary: summary, deadline: deadline, result: result)
    }

    private var thinkingRow: some View {
        HStack(spacing: Spectrum.Space.sm) {
            RavenMark(size: 14, color: Spectrum.wordmarkAccent.opacity(0.85))
            Text("Thinking on Raven…")
                .font(.system(size: Spectrum.TypeSize.control))
                .foregroundStyle(Spectrum.secondary)
                .fusionShimmerText(isActive: true)
        }
        .accessibilityLabel("Thinking on Raven")
        .accessibilityIdentifier("raven.chat.thinking")
    }

    private var composer: some View {
        let canSubmit = controller.canSend && !controller.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            TextField("Message Raven…", text: $controller.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: Spectrum.TypeSize.body))
                .foregroundStyle(Spectrum.text)
                .lineLimit(1...6)
                .focused($isComposerFocused)
                .disabled(!controller.isLinked || (!controller.isPeerOnline && !controller.isRunActive))
                .onSubmit {
                    if canSubmit { controller.sendDraft() }
                }
                .padding(.horizontal, 4)
                .padding(.top, 2)
                .accessibilityIdentifier("raven.chat.composer")

            HStack(spacing: Spectrum.Space.sm) {
                if controller.supportsModels && (!controller.models.isEmpty || controller.modelSelectionLabel != "Default model") {
                    modelChip
                }

                Spacer(minLength: 0)

                if controller.isRunActive {
                    Button {
                        controller.stop()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Spectrum.primaryButtonText)
                            .frame(width: 28, height: 28)
                            .background(Spectrum.primaryButton, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Stop reply")
                    .accessibilityLabel("Stop reply")
                    .accessibilityIdentifier("raven.chat.stop")
                } else {
                    Button {
                        controller.sendDraft()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(canSubmit ? Spectrum.primaryButtonText : Spectrum.tertiary)
                            .frame(width: 28, height: 28)
                            .background(canSubmit ? Spectrum.primaryButton : Spectrum.interactive, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit)
                    .help("Send to Raven")
                    .accessibilityLabel("Send message")
                    .accessibilityIdentifier("raven.chat.send")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Spectrum.composer, in: RoundedRectangle(cornerRadius: Spectrum.Radius.compactComposer, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Spectrum.Radius.compactComposer, style: .continuous)
                .strokeBorder(Spectrum.composerBorder, lineWidth: 1)
        )
        .shadow(color: Spectrum.composerShadow, radius: Spectrum.Metric.composerShadowBlur, y: Spectrum.Metric.composerShadowOffset)
        .frame(maxWidth: Spectrum.Metric.threadWidth)
    }

    private var modelChip: some View {
        Menu {
            if controller.canResetModelSelection {
                Button("Use default model") { controller.resetModelSelection() }
                Divider()
            }
            ForEach(controller.models, id: \.id) { model in
                Button {
                    controller.selectModel(model.id)
                } label: {
                    if model.id == controller.selectedModel?.id {
                        Label(model.name, systemImage: "checkmark")
                    } else {
                        Text(model.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "cpu")
                    .font(.system(size: 10, weight: .medium))
                Text(controller.modelSelectionLabel)
                    .font(.system(size: Spectrum.TypeSize.small, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .foregroundStyle(Spectrum.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Spectrum.raised, in: Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Spectrum.separator, lineWidth: 0.5)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(Spectrum.secondary)
        .disabled(controller.isRunActive)
        .accessibilityLabel("Model: \(controller.modelSelectionLabel)")
        .accessibilityIdentifier("raven.chat.modelChip")
    }

    private var selectedProjectName: String? {
        guard let id = controller.selectedProjectID else { return controller.projects.first?.name }
        return controller.projects.first(where: { $0.id == id })?.name
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        let target = controller.isThinking ? "raven-thinking" : controller.messages.last?.id
        guard let target else { return }
        withAnimation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion)) {
            proxy.scrollTo(target, anchor: .bottom)
        }
    }
}


struct NativeRavenApprovalCard<Controller: NativeRavenChatPresenting>: View {
    let controller: Controller
    let approvalID: String
    let summary: String
    let deadline: Date
    let result: Bool?

    var body: some View {
        let accentColor: Color = switch result {
        case .none: Spectrum.warning
        case .some(true): Spectrum.success
        case .some(false): Spectrum.tertiary
        }
        let alreadySent = controller.decisionsSent.contains(approvalID)

        return TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, Int(deadline.timeIntervalSince(context.date).rounded(.up)))
            let isExpired = result == nil && remaining <= 0

            HStack(spacing: 0) {
                Rectangle()
                    .fill(accentColor)
                    .frame(width: 3)

                VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                    HStack(spacing: Spectrum.Space.sm) {
                        Image(systemName: result == nil ? "hand.raised" : (result == true ? "checkmark.circle" : "xmark.circle"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(accentColor)
                            .accessibilityHidden(true)
                        Text(result == nil ? (isExpired ? "Approval expired" : "Approval requested") : (result == true ? "Approved" : "Denied"))
                            .font(.system(size: Spectrum.TypeSize.control, weight: .semibold))
                            .foregroundStyle(Spectrum.text)
                        Spacer()
                        if result == nil && !isExpired {
                            Text(String(format: "%d:%02d", remaining / 60, remaining % 60))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(remaining <= 15 ? Spectrum.warning : Spectrum.tertiary)
                        }
                    }

                    Text(summary)
                        .font(.system(size: Spectrum.TypeSize.control))
                        .foregroundStyle(Spectrum.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    if result == nil && !isExpired {
                        HStack(spacing: Spectrum.Space.sm) {
                            Spacer()
                            Button("Deny") {
                                controller.decide(approvalID: approvalID, allow: false)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(alreadySent || !controller.isRunActive)
                            .accessibilityIdentifier("raven.approval.deny.\(approvalID)")

                            Button("Approve") {
                                controller.decide(approvalID: approvalID, allow: true)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(alreadySent || !controller.isRunActive)
                            .accessibilityIdentifier("raven.approval.approve.\(approvalID)")
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(Spectrum.Space.md)
            }
            .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous)
                    .strokeBorder(Spectrum.separator, lineWidth: 0.5)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("raven.approval.card.\(approvalID)")
        }
    }
}
