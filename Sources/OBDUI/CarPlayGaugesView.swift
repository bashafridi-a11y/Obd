#if os(iOS)
import SwiftUI
import OBDKit

/// Phone-side editor for the CarPlay gauge list: choose, reorder, remove.
/// CarPlay itself can only show or hide gauges (no drag-to-reorder there).
struct CarPlayGaugesView: View {
    @ObservedObject var model: AppModel

    private var chosen: [String] { model.layout.carPlaySignalIDs }

    var body: some View {
        List {
            Section {
                ForEach(chosen, id: \.self) { id in
                    HStack {
                        Text(model.specs[id]?.name ?? id)
                        Spacer()
                        Text(model.formatted(id)).foregroundColor(.secondary).monospacedDigit()
                    }
                }
                .onMove { from, to in model.layout.moveCarPlay(from: from, to: to) }
                .onDelete { offsets in
                    for id in offsets.map({ chosen[$0] }) { model.layout.toggleCarPlay(id) }
                }
            } header: {
                Text("On CarPlay (\(chosen.count) of \(DashboardLayout.carPlayLimit))")
            } footer: {
                Text(model.layout.carPlay.isEmpty
                     ? "Following the first dashboard page. Any change here gives CarPlay its own list."
                     : "Drag to reorder, swipe to remove.")
            }

            Section("Add") {
                let available = model.allSpecs.filter { !chosen.contains($0.id) }
                if available.isEmpty { Text("Every gauge is shown").foregroundColor(.secondary) }
                ForEach(available) { spec in
                    Button {
                        model.layout.toggleCarPlay(spec.id)
                    } label: {
                        HStack {
                            Image(systemName: "plus.circle.fill").foregroundColor(.green)
                            Text(spec.name)
                            if !spec.verified {
                                Spacer()
                                Text("not verified").font(.caption).foregroundColor(.orange)
                            }
                        }
                    }
                    .disabled(chosen.count >= DashboardLayout.carPlayLimit)
                }
            }

            if !model.layout.carPlay.isEmpty {
                Section {
                    Button("Follow the first dashboard page again") { model.layout.carPlay = [] }
                }
            }
        }
        .navigationTitle("CarPlay gauges")
        .toolbar { EditButton() }
    }
}
#endif
