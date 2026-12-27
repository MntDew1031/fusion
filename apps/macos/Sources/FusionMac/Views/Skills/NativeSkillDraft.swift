import FusionCore
import SwiftUI

/// Opens a draft from a reply in the skill editor. Nothing is saved until the user chooses Save there.
@MainActor @Observable
final class NativeSkillDraftReviewer {
    struct Draft: Identifiable {
        let id = UUID()
        let skill: NativeSkill
    }

    var draft: Draft?

    /// The transcript records which reply received the creator instructions.
    static func allows(_ messageID: UUID, in items: [NativeChatTranscriptItem]) -> Bool {
        var isReply = false
        for item in items {
            switch item {
            case .message(let message, _):
                isReply = message.role == .assistant && message.id == messageID
            case .skills(_, let uses) where isReply:
                return uses.contains(where: \.isCreator)
            default: break
            }
        }
        return false
    }
}

extension EnvironmentValues {
    @Entry var skillDraftReviewer: NativeSkillDraftReviewer?
}

/// A draft in a reply: its name, when to use it, and a button that opens it.
struct NativeSkillDraftCard: View {
    let text: String
    let review: (NativeSkill) -> Void

    var body: some View {
        let skill = NativeSkill(draft: text)
        HStack(alignment: .center, spacing: Spectrum.Space.md) {
            Image(systemName: "text.book.closed")
                .foregroundStyle(Spectrum.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(skill.name.isEmpty ? "Skill draft" : skill.name)
                    .foregroundStyle(Spectrum.text)
                    .lineLimit(1)
                Text(skill.description.isEmpty ? "The draft does not say when to use it." : skill.description)
                    .foregroundStyle(Spectrum.secondary)
                    .lineLimit(3)
                Text("Draft, not saved")
                    .font(.system(size: Spectrum.TypeSize.small))
                    .foregroundStyle(Spectrum.subtleText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Review…") { review(skill) }
                .help("Open the draft. You can change it before you save it.")
                .accessibilityIdentifier("chat.skillDraft.review")
        }
        .font(.system(size: Spectrum.TypeSize.control))
        .padding(Spectrum.Space.md)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.skillDraft")
    }
}

struct NativeSkillDraftReview: ViewModifier {
    let reviewer: NativeSkillDraftReviewer
    let store: NativeExtensionsStore?
    /// Asked only when a draft opens.
    let projects: () -> [NativeChatProjectReference]

    func body(content: Content) -> some View {
        @Bindable var reviewer = reviewer
        content.sheet(item: $reviewer.draft) { draft in
            if let store {
                NativeSkillEditor(original: nil, draft: draft.skill, projects: projects(),
                    existing: { name in store.skills.first { $0.name == name } },
                    onReplace: {
                        try await store.save($0, replacing: $1)
                        reviewer.draft = nil
                    }, onSave: {
                        try await store.save($0, replacing: nil)
                        reviewer.draft = nil
                    }, onCancel: { reviewer.draft = nil })
            }
        }
    }
}

extension NativeChatLibraryService {
    /// Projects that have a chat, and the open one. A skill can be limited to these.
    func skillProjects(including open: [NativeChatProjectReference] = []) -> [NativeChatProjectReference] {
        var named: [String: NativeChatProjectReference] = [:]
        for project in threads.compactMap(\.project) + open { named[project.key] = project }
        return named.values.sorted { ($0.displayName.lowercased(), $0.key) < ($1.displayName.lowercased(), $1.key) }
    }
}
