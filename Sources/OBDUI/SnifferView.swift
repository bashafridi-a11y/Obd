#if os(iOS)
import SwiftUI
import OBDKit

public struct SnifferView: View {
    @ObservedObject var model: AppModel
    @State private var monitorCommand = "ATMA"

    public init(model: AppModel) { self.model = model }

    private struct MonitorMode: Identifiable {
        let title: String
        let command: String
        var id: String { command }
    }

    private static let commands = [
        MonitorMode(title: "All traffic (ATMA)", command: "ATMA"),
        MonitorMode(title: "Replies to tester (ATMR F1)", command: "ATMRF1"),
        MonitorMode(title: "Sent by tester (ATMT F1)", command: "ATMTF1"),
    ]

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Monitor", selection: $monitorCommand) {
                        ForEach(Self.commands) { Text($0.title).tag($0.command) }
                    }
                    .disabled(model.isSniffing)
                    Button {
                        Task {
                            if model.isSniffing { await model.stopSniffer() } else { await model.startSniffer(command: monitorCommand) }
                        }
                    } label: {
                        Label(model.isSniffing ? "Stop" : "Start", systemImage: model.isSniffing ? "stop.fill" : "record.circle")
                    }
                    .disabled(model.session == nil)
                    TextField("Filter by id (e.g. 7E or 13>)", text: $model.sniffer.filter)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                } footer: {
                    Text("\(model.sniffer.totalFrames) frames, \(model.sniffer.rows.count) ids"
                         + (model.sniffer.bufferOverflows > 0 ? ", \(model.sniffer.bufferOverflows) adapter buffer overflows" : "")
                         + ". Polling pauses while monitoring. Changed bytes are highlighted; the number under each byte counts its changes.")
                }

                if model.sniffer.totalFrames == 0 {
                    Section {
                        Text(model.isSniffing
                             ? "Listening… no frames yet."
                             : "No frames captured.")
                            .font(.subheadline.weight(.semibold))
                        Text("K-Line buses, like the Land Cruiser 100's, are silent unless another diagnostic tool is talking, so the sniffer shows nothing there; use the Terminal instead. CAN cars usually show broadcast frames.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        if let e = model.lastError {
                            Text(e).font(.footnote).foregroundColor(.red)
                        }
                    }
                }
                Section("Frames") {
                    ForEach(model.sniffer.visibleRows) { row in
                        SnifferRowView(row: row)
                            .swipeActions {
                                Button("Mute") { model.sniffer.muted.insert(row.id) }.tint(.gray)
                            }
                    }
                }
                if !model.sniffer.muted.isEmpty {
                    Section {
                        Button("Unmute \(model.sniffer.muted.count) ids") { model.sniffer.muted.removeAll() }
                    }
                }
            }
            .navigationTitle("Sniffer")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        ShareLink("Export capture for analyzer", item: model.snifferExport())
                        Button("Clear", role: .destructive) { model.sniffer.clear() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
    }
}

struct SnifferRowView: View {
    let row: SnifferRow

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(row.id).font(.system(.subheadline, design: .monospaced).weight(.bold))
                Spacer()
                Text("×\(row.count)").font(.caption.monospacedDigit())
                Text(String(format: "%.1f Hz", row.rateHz)).font(.caption.monospacedDigit()).foregroundColor(.secondary)
                if row.badChecksums > 0 {
                    Text("cs✗\(row.badChecksums)").font(.caption2).foregroundColor(.red)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(row.data.indices, id: \.self) { i in
                        VStack(spacing: 0) {
                            Text(String(format: "%02X", row.data[i]))
                                .font(.system(size: 14, design: .monospaced))
                                .padding(.horizontal, 3)
                                .background(row.changed.indices.contains(i) && row.changed[i] ? Color.yellow.opacity(0.6) : Color.clear)
                                .cornerRadius(3)
                            Text(i < row.changeCounts.count && row.changeCounts[i] > 0 ? "\(row.changeCounts[i])" : " ")
                                .font(.system(size: 8))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }
}
#endif
