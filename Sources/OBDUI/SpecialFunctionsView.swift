#if os(iOS)
import SwiftUI
import OBDKit

/// Diagnostics → Special functions: the profile's service resets and routines, grouped by
/// category. Guided procedures only; nothing here writes to the vehicle.
struct SpecialFunctionsView: View {
    let functions: [VehicleProfile.SpecialFunction]

    private var categories: [String] {
        var seen = Set<String>()
        return functions.map(\.category).filter { seen.insert($0).inserted }
    }

    var body: some View {
        List {
            if functions.isEmpty {
                Text("This vehicle profile defines no special functions.").foregroundColor(.secondary)
            }
            ForEach(categories, id: \.self) { category in
                Section(category) {
                    ForEach(functions.filter { $0.category == category }) { f in
                        NavigationLink {
                            SpecialFunctionDetail(function: f)
                        } label: {
                            HStack {
                                Text(f.name)
                                Spacer()
                                AvailabilityBadge(availability: f.availability)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Special functions")
    }
}

private struct AvailabilityBadge: View {
    let availability: VehicleProfile.SpecialFunction.Availability

    var body: some View {
        switch availability {
        case .guide: Text("Guided").font(.caption).foregroundColor(.blue)
        case .unavailable: Text("Not reachable yet").font(.caption).foregroundColor(.orange)
        case .notFitted: Text("Not fitted").font(.caption).foregroundColor(.secondary)
        }
    }
}

private struct SpecialFunctionDetail: View {
    let function: VehicleProfile.SpecialFunction
    @State private var done: Set<Int> = []

    var body: some View {
        List {
            Section { Text(function.summary) }
            if let w = function.warnings, !w.isEmpty {
                Section("Before you start") {
                    ForEach(w, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").foregroundColor(.orange) }
                }
            }
            if let steps = function.steps, !steps.isEmpty {
                Section("Steps (tap to tick off)") {
                    ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                        Button {
                            if done.contains(i) { done.remove(i) } else { done.insert(i) }
                        } label: {
                            HStack(alignment: .top) {
                                Image(systemName: done.contains(i) ? "checkmark.circle.fill" : "\(i + 1).circle")
                                    .foregroundColor(done.contains(i) ? .green : .accentColor)
                                Text(step).foregroundColor(.primary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(function.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
