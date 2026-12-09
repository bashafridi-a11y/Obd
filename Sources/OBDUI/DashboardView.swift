#if os(iOS)
import SwiftUI
import UIKit
import OBDKit

public struct DashboardView: View {
    @ObservedObject var model: AppModel
    @State private var page = 0
    @State private var editing = false
    @State private var aiQuestion: AIQuestion?

    public init(model: AppModel) { self.model = model }

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 12)]

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    ConnectionBanner(model: model)
                    if let w = model.lastWarning, model.dashboard.activeWarnings.contains(w.signalID) {
                        Label(w.text, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(10)
                            .frame(maxWidth: .infinity)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.red))
                    }
                    if model.layout.pages.count > 1 {
                        Picker("Page", selection: $page) {
                            ForEach(model.layout.pages.indices, id: \.self) { Text("Page \($0 + 1)").tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(currentPage, id: \.self) { id in
                                if let spec = model.spec(id) {
                                    GaugeTile(spec: spec,
                                              display: GaugeDisplay(spec: spec,
                                                                    reading: model.dashboard.readings[id],
                                                                    converter: model.converter,
                                                                    stale: model.isConnected && model.dashboard.isStale(id, now: context.date)))
                                        .contextMenu { styleMenu(id) }
                                }
                            }
                        }
                    }
                    TripCard(model: model)
                }
                .padding()
            }
            .navigationTitle(model.profile?.vehicle?.model ?? "Dashboard")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Edit") { editing = true }
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        aiQuestion = AIQuestion()
                    } label: {
                        Label("Ask AI", systemImage: "sparkles")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    ConnectButton(model: model)
                }
            }
            .sheet(isPresented: $editing) {
                GaugePicker(model: model, page: page)
            }
            .sheet(item: $aiQuestion) { q in
                AIChatView(model: model, question: q.text)
            }
        }
    }

    private var currentPage: [String] {
        model.layout.pages.indices.contains(page) ? model.layout.pages[page] : []
    }

    @ViewBuilder
    private func styleMenu(_ id: String) -> some View {
        ForEach(GaugeSpec.Style.allCases, id: \.self) { style in
            Button(style.rawValue.capitalized) { model.layout.styleOverrides[id] = style }
        }
        Divider()
        Button("Remove", role: .destructive) { model.layout.toggle(id, page: page) }
    }
}

struct ConnectButton: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.isBusy {
            ProgressView()
        } else if model.session != nil {
            Button("Disconnect") { Task { await model.disconnect() } }
        } else {
            Button("Connect") { Task { await model.connect() } }
                .buttonStyle(.borderedProminent)
        }
    }
}

struct ConnectionBanner: View {
    @ObservedObject var model: AppModel
    @State private var showFullError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle().fill(color).frame(width: 10, height: 10)
                Text(model.activity ?? model.state.displayText).font(.subheadline.weight(.medium))
                Spacer()
                if let r = model.report {
                    Text(r.bus.label).font(.caption).foregroundColor(.secondary)
                }
            }
            if let e = model.lastError {
                Text(e).font(.caption).foregroundColor(.red)
                    .lineLimit(showFullError ? nil : 4)
                    .onTapGesture { showFullError.toggle() }
                    .contextMenu { Button("Copy") { UIPasteboard.general.string = e } }
                if !showFullError {
                    Text("Tap to show all, hold to copy").font(.caption2).foregroundColor(.secondary)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemBackground)))
    }

    private var color: Color {
        switch model.state {
        case .polling, .ready: return .green
        case .recovering, .connectingTransport, .resettingAdapter, .configuringAdapter, .initializingBus: return .orange
        case .failed: return .red
        case .disconnected: return .gray
        }
    }
}

struct TripCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let c = model.converter
        let t = model.trip
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Trip").font(.headline)
                Spacer()
                Button("Reset") { model.resetTrip() }.font(.caption)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                GridRow {
                    stat("Distance", c.format(t.distanceKm, unit: "km", decimals: 1))
                    stat("Fuel used", c.format(t.fuelLitres, unit: "L", decimals: 2))
                }
                GridRow {
                    stat("Average", t.averageLitresPer100km.map { c.format($0, unit: "L/100km", decimals: 1) } ?? "—")
                    stat("Now", model.instantLitresPer100km.map { c.format($0, unit: "L/100km", decimals: 1) } ?? "—")
                }
                GridRow {
                    stat("Avg speed", c.format(t.averageSpeedKmh, unit: "km/h", decimals: 0))
                    stat("Max speed", c.format(t.maxSpeedKmh, unit: "km/h", decimals: 0))
                }
                GridRow {
                    stat("Time", Self.duration(t.duration))
                    stat("Cost", t.cost.map { String(format: "%.2f", $0) } ?? "—")
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemBackground)))
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.caption2).foregroundColor(.secondary)
            Text(value).font(.subheadline.monospacedDigit())
        }
    }

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }
}

/// Choose which signals appear on a dashboard page.
struct GaugePicker: View {
    @ObservedObject var model: AppModel
    let page: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("On this page (drag to reorder)") {
                    ForEach(pageIDs, id: \.self) { id in
                        Text(model.specs[id]?.name ?? id)
                    }
                    .onMove { model.layout.move(page: page, from: $0, to: $1) }
                    .onDelete { idx in idx.map { pageIDs[$0] }.forEach { model.layout.toggle($0, page: page) } }
                }
                Section("Available signals") {
                    ForEach(model.allSpecs) { spec in
                        Button {
                            model.layout.toggle(spec.id, page: page)
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(spec.name).foregroundColor(.primary)
                                    Text(spec.unit ?? "").font(.caption).foregroundColor(.secondary)
                                }
                                Spacer()
                                if !spec.verified {
                                    Text("unverified").font(.caption2).foregroundColor(.orange)
                                }
                                if pageIDs.contains(spec.id) {
                                    Image(systemName: "checkmark").foregroundColor(.accentColor)
                                }
                            }
                        }
                    }
                }
                Section {
                    Button("Add page") { model.layout.pages.append([]) }
                    Button("Reset min/max statistics") { model.resetStatistics() }
                    if let p = model.profile {
                        Button("Restore default layout", role: .destructive) {
                            model.layout = GaugeCatalog.defaultLayout(for: p)
                        }
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Gauges")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private var pageIDs: [String] {
        model.layout.pages.indices.contains(page) ? model.layout.pages[page] : []
    }
}

extension BusKind {
    var label: String {
        switch self {
        case .kLine: return "K-Line"
        case .can11: return "CAN 11-bit"
        case .can29: return "CAN 29-bit"
        case .j1850: return "J1850"
        case .unknown: return "—"
        }
    }
}
#endif
