import AVFAudio
import CoreLocation
import Observation
import Photos

/// Location, photo-library and microphone authorization in one observable place.
/// Background tracking needs "Always": iOS only offers it after "When In Use" was granted.
@MainActor
@Observable
final class PermissionsManager: NSObject {
    private(set) var locationStatus: CLAuthorizationStatus
    private(set) var photoStatus: PHAuthorizationStatus
    private(set) var microphoneGranted: Bool

    @ObservationIgnored private let locationManager: CLLocationManager

    override init() {
        let manager = CLLocationManager()
        locationManager = manager
        locationStatus = manager.authorizationStatus
        photoStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        microphoneGranted = AVAudioApplication.shared.recordPermission == .granted
        super.init()
        manager.delegate = self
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

    func requestMicrophone() async {
        microphoneGranted = await AVAudioApplication.requestRecordPermission()
    }
}

extension PermissionsManager: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in self.locationStatus = status }
    }
}
