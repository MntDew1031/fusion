import SwiftUI

struct NativeMemoryTransferNoteSelection: View {
    let paths: [String]
    @Binding var excluded: Set<String>

    var body: some View {
        DisclosureGroup("Notes to import (\(paths.filter { !excluded.contains($0) }.count) of \(paths.count))") {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(paths, id: \.self) { path in
                        Toggle(isOn: Binding(get: { !excluded.contains(path) }, set: { include in
                            if include { excluded.remove(path) } else { excluded.insert(path) }
                        })) { Text(verbatim: path) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 160)
        }.accessibilityIdentifier("memory.transfer.notes")
    }
}
