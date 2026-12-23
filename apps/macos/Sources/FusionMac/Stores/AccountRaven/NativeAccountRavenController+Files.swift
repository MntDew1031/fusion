import CoreGraphics
import Foundation
import FusionCore

/// A file from an earlier message that this send could include.
struct NativeAccountRavenEarlierFile: Identifiable, Equatable {
    enum Source: Equatable { case sameDestination, local, otherProvider }
    let attachment: NativeAccountRavenAttachment
    let source: Source
    var id: String { attachment.id }
}

/// A saved file whose digest matched, ready to show inside Fusion.
struct NativeAccountRavenOpenedFile: Identifiable {
    enum Content {
        case picture(CGImage)
        case pdf(Data)
        case text(String)
    }
    let attachment: NativeAccountRavenAttachment
    let content: Content
    var id: String { attachment.id }

    static func read(_ attachment: NativeAccountRavenAttachment, data: Data) -> Self? {
        if attachment.isPicture {
            return NativeRavenAttachmentPreparation.image(from: data, longest: 2_400).map { .init(attachment: attachment, content: .picture($0)) }
        }
        if attachment.type == "application/pdf" {
            return data.starts(with: Data("%PDF-".utf8)) ? .init(attachment: attachment, content: .pdf(data)) : nil
        }
        return String(data: data, encoding: .utf8).map { .init(attachment: attachment, content: .text($0)) }
    }
}

extension NativeAccountRavenController {
    /// Shown only when this Cloud and the chosen Node both offer files.
    var offersAttachments: Bool { attachmentsOffered && isPeerOnline }

    /// Why files cannot be added right now, or nil when they can.
    var attachmentObstacle: String? {
        guard offersAttachments else { return "Attachments are unavailable for this route." }
        if tray.room == 0 { return "A message can include up to four files." }
        if isClearingThread { return "Wait for the conversation to clear." }
        if isThreadFull { return "This conversation is full. Clear it to keep chatting." }
        if selectedModel == nil || routeRequiresSelection { return "Choose a model before adding files." }
        return uploadTarget == nil ? "Syncing the conversation before you can add files." : nil
    }

    var readsPictures: Bool { selectedRoute?.readsPictures == true }

    var attachmentNotice: String? {
        guard !tray.isEmpty else { return nil }
        if isPeerOnline, privacyReview != nil, !attachmentsOffered {
            return "Attachments are unavailable for this route. Your draft is still here."
        }
        if selectedRoute != nil, !readsPictures, tray.items.contains(where: { $0.isPicture && $0.problem == nil }) {
            return NativeRavenAttachmentProblem.vision
        }
        return nil
    }

    private var attachmentsAreReady: Bool {
        tray.isEmpty || (offersAttachments && tray.isReady && (!tray.hasPictures || readsPictures))
    }

    /// Whether the message box holds something that can go now. A message can be files alone.
    var canSendDraft: Bool {
        canSend && attachmentsAreReady && (!tray.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func addFiles(_ choices: [NativeRavenAttachmentTray.Choice]) {
        guard !choices.isEmpty else { return }
        if let attachmentObstacle { return tray.explain(attachmentObstacle) }
        // The message changed, so what else it may share is chosen again.
        resetPrivacyChoices()
        tray.add(choices)
    }

    // MARK: Earlier files

    /// Files in the part of the conversation Cloud can send again. A server model reads them already.
    var earlierFiles: [NativeAccountRavenEarlierFile] {
        guard attachmentsOffered, isExternalRecipient, let route = selectedRoute else { return [] }
        let rows = historyRows
        let head = rows.last?.sequence ?? 0
        var result: [NativeAccountRavenEarlierFile] = []
        for message in rows where message.role == .user && message.sequence > head - 12 {
            let reply = rows.first { $0.runId == message.runId && $0.role == .assistant }
            let locality = message.attachmentRoute?.locality ?? reply?.model?.locality
            let source: NativeAccountRavenEarlierFile.Source
            if locality == "local" { source = .local }
            else if message.attachmentRoute?.destinationId == route.destinationId { source = .sameDestination }
            else { source = .otherProvider }
            for file in message.attachments ?? [] where !file.isUnavailable {
                result.append(.init(attachment: file, source: source))
            }
        }
        return result
    }

    /// Why an earlier file cannot be chosen right now, or nil when it can.
    func obstacle(_ file: NativeAccountRavenEarlierFile) -> String? {
        if file.attachment.isPicture && !readsPictures { return "This model can't read pictures." }
        if file.source == .local && !privacyChoices.priorLocal {
            return "First include earlier questions and replies from Your server."
        }
        if file.source == .otherProvider && !privacyChoices.priorOtherProviders {
            return "First include earlier questions and replies from other providers."
        }
        if privacyChoices.earlierFiles.contains(file.id) { return nil }
        let chosen = earlierFiles.filter { privacyChoices.earlierFiles.contains($0.id) }.map(\.attachment)
        if tray.items.count + chosen.count >= NativeAccountRavenAttachment.maximumCount {
            return "A message can include up to four files."
        }
        var bytes = file.attachment.size
        for item in tray.items { bytes += item.attachment?.size ?? item.byteCount }
        for other in chosen { bytes += other.size }
        return bytes > NativeAccountRavenAttachment.maximumTurnBytes
            ? "A message can include up to 20 MB of files." : nil
    }

    // MARK: Files in the conversation

    func attachments(for messageID: String) -> [NativeAccountRavenAttachment] {
        historyRows.first { Self.messageID($0) == messageID }?.attachments ?? sentFiles[messageID] ?? []
    }

    /// Names the earlier files Cloud left out of one reply.
    func omittedNotice(for messageID: String) -> String? {
        guard let omittedFiles, omittedFiles.messageID == messageID else { return nil }
        let saved = historyRows.flatMap { $0.attachments ?? [] }
        let names = omittedFiles.files.ids.compactMap { id in
            saved.first { $0.id.lowercased() == id.lowercased() && !$0.isUnavailable }?.name
        }
        if !names.isEmpty { return "Earlier files not included in this reply: \(names.joined(separator: ", "))" }
        return omittedFiles.files.count == 1 ? "1 earlier file was not included in this reply."
            : "\(omittedFiles.files.count) earlier files were not included in this reply."
    }
}
