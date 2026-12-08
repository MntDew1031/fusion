import AppKit
import SwiftUI

struct FixtureView: View {
    let controller: FixtureController
    let choose: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Synthetic test folders only").font(.title2.bold())
            Text("Isolated local sandbox experiment — not the Fusion app, not notarized, and not a release acceptance result.")
                .foregroundStyle(.secondary)
            Text(controller.input?.redactedSelection ?? "No valid bundled fixture input. Use the dedicated staging script.")
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            HStack {
                Button("Choose synthetic folder…", action: choose).disabled(controller.input == nil || !controller.canAct)
                Button("Close access") { Task { await controller.perform(.close) } }
                if controller.busy { ProgressView().controlSize(.small) }
            }
            .disabled(controller.busy || controller.picking || controller.closing || controller.closed)
            Text(controller.snapshot.selection == nil ? "No selection — select the folder again. No saved bookmark is resolved at launch." : "Selected read-only scope is active.")
            HStack {
                Button("Read selected names/types") { Task { await controller.perform(.readSelected) } }
                Button("Test unselected sibling") { Task { await controller.perform(.readSibling) } }
                Button("Test memory-only bookmark") { Task { await controller.perform(.bookmarkRoundTrip) } }
            }
            .disabled(controller.snapshot.selection == nil || !controller.canAct)
            HStack {
                Button("Run read-only probe") { Task { await controller.perform(.probeReadOnly) } }
                    .disabled(controller.snapshot.selection == nil || !controller.canAct)
                Text("Separate action: attempts one unique EMPTY sentinel in selected. Creation must be denied.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let counts = controller.snapshot.counters
            Text("Scope attempts \(counts.attempts) · successful starts \(counts.starts) · failed starts \(counts.failedStarts) · stops \(counts.stops) · active \(counts.active)")
                .font(.system(.caption, design: .monospaced))
            HSplitView {
                GroupBox("Names / types only") {
                    ScrollView { VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(controller.snapshot.entries.enumerated()), id: \.offset) { _, value in Text(value).textSelection(.enabled) }
                    }.frame(maxWidth: .infinity, alignment: .leading) }.frame(minWidth: 240)
                }
                GroupBox("Observed results — keep failures") {
                    ScrollView { VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(controller.snapshot.events.enumerated()), id: \.offset) { _, value in Text(value).textSelection(.enabled) }
                    }.frame(maxWidth: .infinity, alignment: .leading) }.frame(minWidth: 350)
                }
            }
            .font(.caption)
            Text("No persisted bookmark bytes or file contents. Relaunch/reboot, macOS 14, signed distribution, provider volumes, and production wiring remain unproven. Close access before host cleanup.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20).frame(minWidth: 900, minHeight: 620)
    }
}
