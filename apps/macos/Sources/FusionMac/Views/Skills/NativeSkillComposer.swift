import AppKit
import FusionCore
import SwiftUI

/// The list above the message box while the draft is a slash and the start of a skill's name.
/// It never changes the draft by itself: text goes out as typed unless the user picks a row.
@MainActor @Observable
final class NativeSkillSlashList {
    private(set) var matches: [NativeSkill] = []
    private(set) var highlighted: UUID?
    private var query: String?
    private var dismissedDraft: String?
    /// The list can open under a resting pointer. Only a pointer that moves highlights a row.
    @ObservationIgnored private var pointerAtOpening = NSPoint.zero

    var isOpen: Bool { query != nil }
    var isFiltering: Bool { query?.isEmpty == false }

    /// Nil unless the draft is one slash and an unfinished name.
    nonisolated static func query(in draft: String) -> String? {
        guard draft.first == "/" else { return nil }
        let rest = draft.dropFirst()
        guard rest.count <= 64, rest.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return rest.lowercased()
    }

    /// Names that start with the text come first, then names that contain it.
    nonisolated static func matches(_ query: String, in skills: [NativeSkill]) -> [NativeSkill] {
        let starting = skills.filter { $0.name.hasPrefix(query) }
        return starting + skills.filter { !$0.name.hasPrefix(query) && $0.name.contains(query) }
    }

    func update(draft: String, skills: [NativeSkill], canPick: Bool, pointer: NSPoint = NSEvent.mouseLocation) {
        guard canPick, let query = Self.query(in: draft) else { close(); dismissedDraft = nil; return }
        guard dismissedDraft != draft else { return }
        dismissedDraft = nil
        let found = Self.matches(query, in: skills)
        if !isOpen { pointerAtOpening = pointer }
        if query != self.query || !found.contains(where: { $0.id == highlighted }) { highlighted = nil }
        self.query = query
        matches = found
    }

    func hover(_ id: UUID, pointer: NSPoint = NSEvent.mouseLocation) {
        guard pointer != pointerAtOpening else { return }
        highlighted = id
    }

    func move(_ step: Int) {
        guard isOpen else { return }
        guard let index = matches.firstIndex(where: { $0.id == highlighted }) else {
            highlighted = step > 0 ? matches.first?.id : matches.last?.id
            return
        }
        highlighted = matches[(index + step + matches.count) % matches.count].id
    }

    func dismiss(draft: String) { close(); dismissedDraft = draft }

    private func close() { matches = []; highlighted = nil; query = nil }

    enum Key { case up, down, escape, `return` }
    enum Outcome: Equatable { case ignored, handled, pick(UUID) }

    /// Return belongs to Send until an arrow key or the pointer has highlighted a row.
    func press(_ key: Key, draft: String) -> Outcome {
        guard isOpen else { return .ignored }
        switch key {
        case .up: move(-1); return .handled
        case .down: move(1); return .handled
        case .escape: dismiss(draft: draft); return .handled
        case .return: return highlighted.map(Outcome.pick) ?? .ignored
        }
    }
}

struct NativeSkillSlashListView: View {
    let list: NativeSkillSlashList
    let pick: (NativeSkill) -> Void
    var skillsAreReady: Bool = true
    @Environment(\.openWindow) private var openWindow
    @AppStorage(NativeSettingsTab.storageKey) private var settingsTab = NativeSettingsTab.models

    var body: some View {
        Group {
            if list.matches.isEmpty {
                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                    Text(emptyReason)
                        .foregroundStyle(Spectrum.secondary)
                    Button("Open Skills settings") {
                        settingsTab = .skills
                        openWindow(id: FusionSettingsView.windowID)
                    }
                    .accessibilityIdentifier("chat.composer.skillList.settings")
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Spectrum.Space.md)
            } else {
                matchingRows
            }
        }
        .background(Spectrum.menu, in: RoundedRectangle(cornerRadius: Spectrum.Radius.xxl, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.xxl, style: .continuous)
                .strokeBorder(Spectrum.separator, lineWidth: 1).allowsHitTesting(false)
        }
        .shadow(color: Spectrum.shadow, radius: 12, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Skills")
        .accessibilityIdentifier("chat.composer.skillList")
    }

    private var emptyReason: String {
        if !skillsAreReady { return "Skills couldn’t be opened." }
        return list.isFiltering ? "No skills match that name." : "No skills are available to pick."
    }

    private var matchingRows: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(list.matches) { skill in row(skill).id(skill.id) }
                }
                .padding(Spectrum.Space.xs)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(CGFloat(list.matches.count), 5.5) * Spectrum.Metric.railControl + Spectrum.Space.sm)
            .onChange(of: list.highlighted) { _, id in if let id { scroll.scrollTo(id) } }
        }
    }

    private func row(_ skill: NativeSkill) -> some View {
        Button { pick(skill) } label: {
            HStack(spacing: Spectrum.Space.sm) {
                Text(skill.name)
                    .foregroundStyle(Spectrum.text)
                    .fixedSize()
                Text(skill.description)
                    .foregroundStyle(Spectrum.secondary)
                    .lineLimit(1)
            }
            .font(.system(size: Spectrum.TypeSize.control))
            .padding(.horizontal, Spectrum.Space.md)
            .frame(maxWidth: .infinity, minHeight: Spectrum.Metric.railControl, alignment: .leading)
            .background(list.highlighted == skill.id ? Spectrum.selection : .clear,
                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.xl, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onContinuousHover { phase in if case .active = phase { list.hover(skill.id) } }
        .help(skill.description)
        .accessibilityLabel("Use \(skill.name)")
        .accessibilityHint(skill.description)
    }
}

/// Picked skills, one chip each, above the text.
struct NativeSkillChips: View {
    let chat: NativeChatPaneStore
    let provider: NativeLocalProviderKind
    @Environment(\.fusionReduceMotion) private var reduceMotion

    var body: some View {
        let picks = chat.skillPicks
        FusionMotionPresence(isPresented: !picks.isEmpty) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spectrum.Space.xs) { chips(picks) }
                VStack(alignment: .leading, spacing: Spectrum.Space.xs) { chips(picks) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(FusionMotion.animation(entering: true, reduceMotion: reduceMotion), value: picks)
        }
    }

    private func chips(_ picks: [NativeSkillPick]) -> some View {
        ForEach(picks) { pick in
            NativeSkillChip(pick: pick, isMissing: chat.extensions?.pickable(pick) == nil,
                            help: Self.help(provider), remove: chat.isRunning ? nil : { chat.removePick(pick) })
                .transition(reduceMotion ? .identity : FusionMotion.reveal)
        }
    }

    static func help(_ provider: NativeLocalProviderKind) -> String {
        provider.isSubscription
            ? "The text of this skill goes to \(provider.displayName) with this message."
            : "The text of this skill goes to the model with this message."
    }
}

struct NativeSkillChip: View {
    let pick: NativeSkillPick
    let isMissing: Bool
    let help: String
    let remove: (() -> Void)?
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: Spectrum.Space.xs) {
            Image(systemName: isMissing ? "exclamationmark.triangle" : "text.book.closed")
                .foregroundStyle(isMissing ? Spectrum.warning : Spectrum.accent)
                .accessibilityHidden(true)
            Text(pick.name).foregroundStyle(Spectrum.text).lineLimit(1).truncationMode(.middle)
            if isMissing { Text("Not available").foregroundStyle(Spectrum.warning).fixedSize() }
            Button { remove?() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Spectrum.secondary)
                    .frame(width: 20, height: 20)
                    .background(isHovered ? Spectrum.composerControlHover : .clear, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(remove == nil)
            .onHover { isHovered = $0 }
            .help("Remove \(pick.name)")
            .accessibilityLabel("Remove \(pick.name)")
        }
        .font(.system(size: Spectrum.TypeSize.small))
        .padding(.leading, Spectrum.Space.sm)
        .padding(.trailing, 3)
        .frame(height: 26)
        // Two filled shapes: a stroke around a fully round end leaves faint marks beside it.
        .background {
            ZStack {
                Capsule().fill(Spectrum.separator)
                Capsule().fill(Spectrum.field).padding(1)
            }
        }
        .help(isMissing ? "This skill was deleted or turned off. Remove it to send." : help)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.composer.skill.\(pick.name)")
    }
}

/// "Use a Skill" in the + menu.
struct NativeSkillMenu: View {
    let chat: NativeChatPaneStore
    let manage: () -> Void

    var body: some View {
        let pickable = chat.extensions?.pickableSkills ?? []
        let skills = pickable.filter { !$0.isBuiltIn }
        Menu("Use a Skill") {
            ForEach(skills) { skill in
                Button(skill.name) { chat.pick(skill) }
                    .help(skill.description)
                    .disabled(!chat.canPickSkill || chat.skillPicks.contains { $0.id == skill.id })
            }
            if !skills.isEmpty { Divider() }
            if let creator = pickable.first(where: \.isBuiltIn) {
                Button("Create a Skill…") { chat.pick(creator) }
                    .help("Describe what you do often. Fusion writes a draft for you to review.")
                    .disabled(!chat.canPickSkill || chat.skillPicks.contains { $0.id == creator.id })
            }
            Button(skills.isEmpty ? "Add a Skill…" : "Manage Skills…", action: manage)
        }
    }
}

/// The quiet line under a reply that names the skills the model was given.
struct NativeSkillUseLine: View {
    let uses: [NativeSkillUse]
    @State private var isExpanded = false

    static func label(_ use: NativeSkillUse) -> String {
        switch use.how {
        case .picked: "\(use.name) · picked"
        case .continued: "\(use.name) · continued"
        case .always: "\(use.name) · always on"
        case .chosen: "\(use.name) · chosen by the model"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            if uses.count == 1, let use = uses.first {
                Text("Skill: \(Self.label(use))")
            } else {
                Button { isExpanded.toggle() } label: {
                    HStack(spacing: Spectrum.Space.xs) {
                        Text("\(uses.count) skills")
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .medium))
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                if isExpanded {
                    ForEach(uses.indices, id: \.self) { Text(Self.label(uses[$0])).padding(.leading, Spectrum.Space.md) }
                }
            }
        }
        .font(.system(size: Spectrum.TypeSize.small))
        .foregroundStyle(Spectrum.subtleText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("The model was given this text. Fusion cannot tell whether it followed it.")
        .accessibilityIdentifier("chat.skillUse")
    }
}

/// Everything the slash list needs around a message box, for chats and side chats.
struct NativeSkillListModifier: ViewModifier {
    let list: NativeSkillSlashList
    let chat: NativeChatPaneStore
    var canPresent: Bool = true
    let pick: (NativeSkill) -> Void

    private struct Input: Equatable {
        let draft: String
        let revisions: [UInt64]
        let picks: [NativeSkillPick]
        let skillsAreReady: Bool
        let isRunning: Bool
        let isArchived: Bool
        let threadID: UUID?
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: Input(draft: chat.draft, revisions: chat.extensions?.revisions ?? [], picks: chat.skillPicks,
                                skillsAreReady: chat.extensions?.skillsAreReady == true,
                                isRunning: chat.isRunning, isArchived: !canPresent,
                                threadID: chat.selectedThreadID), initial: true) { _, input in
                list.update(draft: input.draft, skills: chat.extensions?.pickableSkills.filter { skill in
                    !input.picks.contains { $0.id == skill.id }
                } ?? [], canPick: chat.canPickSkill && !input.isRunning && !input.isArchived)
            }
            .overlay(alignment: .top) {
                // Sits above the message box without moving it.
                FusionMotionPresence(isPresented: canPresent && list.isOpen) {
                    NativeSkillSlashListView(list: list, pick: pick, skillsAreReady: chat.extensions?.skillsAreReady == true)
                }
                    .alignmentGuide(.top) { $0[.bottom] + Spectrum.Space.sm }
            }
            .confirmationDialog(missingTitle, isPresented: Binding(
                get: { chat.missingSkillRetry != nil }, set: { if !$0 { chat.cancelMissingSkillRetry() } }
            ), titleVisibility: .visible, presenting: chat.missingSkillRetry) { retry in
                Button(retry.names.count == 1 ? "Retry Without It" : "Retry Without Them") { chat.retryWithoutMissingSkills(retry) }
                Button("Cancel", role: .cancel) { chat.cancelMissingSkillRetry() }
            } message: { _ in Text("The original message used it. Nothing has been sent yet.") }
    }

    private var missingTitle: String {
        let names = chat.missingSkillRetry?.names ?? []
        return "\(names.formatted(.list(type: .and))) \(names.count == 1 ? "is" : "are") deleted or turned off"
    }
}

extension NativeSkillSlashList {
    /// True when the open list used the key.
    func handle(_ key: Key, draft: String, pick: (NativeSkill) -> Void) -> Bool {
        switch press(key, draft: draft) {
        case .ignored: return false
        case .handled: return true
        case .pick(let id):
            guard let skill = matches.first(where: { $0.id == id }) else { return false }
            pick(skill)
            return true
        }
    }
}
