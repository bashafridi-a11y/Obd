import Foundation
import Observation

/// App-wide UI state. Persistent data lives in SwiftData; this holds only what the session needs.
@MainActor
@Observable
final class AppState {
    /// The trip being recorded, if any.
    var activeTripID: UUID?
    /// The trip open in the timeline / reel editor.
    var selectedTripID: UUID?

    var isRecording: Bool { activeTripID != nil }
}
