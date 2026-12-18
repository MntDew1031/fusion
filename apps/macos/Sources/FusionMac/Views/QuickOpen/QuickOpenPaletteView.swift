import Foundation
import FusionCore
import SwiftUI

struct QuickOpenPaletteView: View {
    @Bindable var store: WorkspaceQuickOpenStore
    let workspace: WorkspaceStore
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var isOpening = false

    var body: some View {
        ZStack {
            // Dismiss overlay when clicking outside
            Color.black.opacity(0.2)
                .ignoresSafeArea()
                .onTapGesture {
                    cancel()
                }

            VStack(spacing: 0) {
                // Top floating palette
                VStack(spacing: 0) {
                    // Search bar
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(Spectrum.secondary)
                            .font(.system(size: 15))

                        let presentationID = store.presentationID
                        QuickOpenSearchField(query: $store.query,
                            isActive: { store.presentationID == presentationID && store.isCurrent(workspace: workspace) },
                            canCancel: { store.isPresented && store.presentationID == presentationID },
                            onOpen: { openSelection() },
                            onNext: { store.selectNext() },
                            onPrevious: { store.selectPrevious() },
                            onCancel: { cancel() })
                            .frame(height: 26)

                        if !store.query.isEmpty {
                            Button {
                                store.query = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Spectrum.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Clear search query")
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 44)

                    Divider()

                    // Results list
                    if store.filteredItems.isEmpty {
                        VStack(spacing: 6) {
                            if store.query.isEmpty {
                                Text(store.discoveryStatus == .searching ? "Finding project files…" : "No project files found")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(Spectrum.secondary)
                                Text("Search uses the folder already approved for this project.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Spectrum.secondary.opacity(0.8))
                            } else {
                                Text("No matching project files found")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(Spectrum.secondary)
                                Text(store.discoveryStatus == .searching ? "Still searching project folders…" : "Try a filename or part of its path.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Spectrum.secondary.opacity(0.8))
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 120)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(spacing: 1) {
                                    ForEach(Array(store.filteredItems.enumerated()), id: \.element.id) { index, item in
                                        QuickOpenItemRow(
                                            item: item,
                                            isSelected: index == store.selectedIndex,
                                            onSelect: {
                                                openSelection(item: item)
                                            }
                                        )
                                        .id(item.id)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .frame(maxHeight: 280)
                            .onChange(of: store.selectedIndex) { _, newIndex in
                                if store.filteredItems.indices.contains(newIndex) {
                                    withAnimation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion)) {
                                        proxy.scrollTo(store.filteredItems[newIndex].id, anchor: .center)
                                    }
                                }
                            }
                        }
                    }

                    Divider()

                    // Footer bar explicitly describing scope
                    HStack {
                        Text(discoveryLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(Spectrum.secondary)
                        Spacer()
                        Text("\(store.filteredItems.count) of \(store.indexedFiles.count) files")
                            .font(.system(size: 11))
                            .foregroundStyle(Spectrum.secondary)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(Spectrum.raised)
                }
                .frame(width: 560)
                .background(Spectrum.menu)
                .clipShape(RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Spectrum.Radius.lg, style: .continuous)
                        .strokeBorder(Spectrum.separator, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.28), radius: 20, x: 0, y: 10)
                .padding(.top, 40)

                Spacer()
            }
        }
    }

    private var discoveryLabel: String {
        switch store.discoveryStatus {
        case .searching: "Searching project folders…"
        case .complete: "Project files · ↑↓ navigate · ↵ open · esc cancel"
        case .partial: "Search limit reached · some files may be missing"
        case .unavailable: "Some folders could not be searched"
        }
    }

    private func cancel() {
        store.dismiss()
        if !workspace.hasPendingConfirmation { workspace.focus(workspace.layout.focusedPaneID) }
    }

    private func openSelection(item clickedItem: QuickOpenFileItem? = nil) {
        guard !isOpening else { return }
        guard store.isCurrent(workspace: workspace) else {
            store.dismiss()
            return
        }
        // Keep an unmatched query open so the user can correct it.
        guard let item = clickedItem ?? store.selectedItem,
              store.filteredItems.contains(where: { $0.entry == item.entry }),
              let targetPaneID = store.targetPaneID else { return }
        // Admit the exact native file intent while discovery membership is live.
        // Its bounded preview then owns the read through palette retirement.
        guard workspace.openProjectFile(item.entry, paneID: targetPaneID,
                                        discovery: store.discovery, isOriginCurrent: store.captureOriginValidator(),
                                        reuseExistingSource: store.fileReference != nil, sourceLine: store.sourceLine) else { return }
        isOpening = true
        store.dismiss()
        workspace.focus(targetPaneID)
    }
}

private struct QuickOpenItemRow: View {
    let item: QuickOpenFileItem
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Image(systemName: fileIcon(for: item.displayName))
                    .foregroundStyle(isSelected ? Spectrum.accent : Spectrum.secondary)
                    .font(.system(size: 13))
                    .frame(width: 18)

                Text(item.displayName)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(Spectrum.text)

                Spacer(minLength: 8)

                if !item.parentPathString.isEmpty {
                    Text(item.parentPathString)
                        .font(.system(size: 11))
                        .foregroundStyle(Spectrum.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? Spectrum.interactive : Color.clear)
            )
            .padding(.horizontal, 6)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isSelected ? "Selected" : "")
        .help(item.fullDisplayPath ?? item.relativePathString)
    }

    private func fileIcon(for name: String) -> String {
        let lower = name.lowercased()
        if lower.hasSuffix(".swift") { return "swift" }
        if lower.hasSuffix(".json") { return "curlybraces" }
        if lower.hasSuffix(".md") || lower.hasSuffix(".txt") { return "doc.plaintext" }
        if lower.hasSuffix(".sh") || lower.hasSuffix(".bash") || lower.hasSuffix(".zsh") { return "terminal" }
        if lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".svg") {
            return "photo"
        }
        return "doc"
    }
}
