import AVFAudio
import CoreLocation
import Observation
import Photos

/// Location, photo-library and microphone authorization in one observable place.
/// Background tracking needs "Always": iOS only offers it after "When In Use" was granted.
@MainActor
@Observable
final class PermissionsManager {
    private(set) var locationStatus: CLAuthorizationStatus
    private(set) var photoStatus: PHAuthorizationStatus
    private(set) var microphoneGranted: Bool

    private let locationManager: CLLocationManager
    /// CLLocationManager holds its delegate weakly.
    private let authorizationObserver: AuthorizationObserver

    init() {
        let manager = CLLocationManager()
        let (statuses, continuation) = AsyncStream.makeStream(of: CLAuthorizationStatus.self)
        let observer = AuthorizationObserver(continuation: continuation)
        manager.delegate = observer

        locationManager = manager
        authorizationObserver = observer
        locationStatus = manager.authorizationStatus
        photoStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        microphoneGranted = AVAudioApplication.shared.recordPermission == .granted

        Task { [weak self] in
            for await status in statuses { self?.locationStatus = status }
        }
    }

    var canTrackInBackground: Bool { locationStatus == .authorizedAlways }
    var canReadPhotos: Bool { photoStatus == .authorized || photoStatus == .limited }

    /// Asks for When In Use first, then Always (the order iOS requires).
    func requestLocation() {
        switch locationStatus {
        case .notDetermined: locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse: locationManager.requestAlwaysAuthorization()
        default: break
        }
    }

    func requestPhotos() async {
        photoStatus = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    /// Re-reads statuses that have no change callback (photo access after the limited picker or
    /// a trip to Settings).
    func refresh() {
        photoStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        microphoneGranted = AVAudioApplication.shared.recordPermission == .granted
    }

    func requestMicrophone() async {
        microphoneGranted = await AVAudioApplication.requestRecordPermission()
    }
}

/// Forwards authorization changes (delivered on the thread that created the manager) as a stream,
/// so the main-actor manager never needs a nonisolated delegate method.
private final class AuthorizationObserver: NSObject, CLLocationManagerDelegate, Sendable {
    let continuation: AsyncStream<CLAuthorizationStatus>.Continuation

    init(continuation: AsyncStream<CLAuthorizationStatus>.Continuation) {
        self.continuation = continuation
        super.init()
    }

    deinit { continuation.finish() }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        continuation.yield(manager.authorizationStatus)
    }
}
