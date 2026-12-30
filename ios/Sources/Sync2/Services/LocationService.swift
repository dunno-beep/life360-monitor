import Foundation
import CoreLocation
import UIKit

final class LocationService: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let queue = DispatchQueue(label: "sync2.location")
    var onLocation: (([String: Any]) -> Void)?
    var onAlert: ((String, String, Bool) -> Void)?
    var enabled = false
    var geofencesEnabled = true
    private var oneShotCompletion: ((Result<CLLocation, Error>) -> Void)?
    private var oneShotTimeout: DispatchWorkItem?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = kCLDistanceFilterNone
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = false
        manager.pausesLocationUpdatesAutomatically = false
    }

    var status: PermissionStatus {
        switch manager.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        case .authorizedAlways, .authorizedWhenInUse: return .authorized
        @unknown default: return .denied
        }
    }

    func requestIfNeeded() {
        if PermissionPolicy.shouldRequest(status) {
            manager.requestAlwaysAuthorization()
        }
    }

    func apply(enabled: Bool) {
        self.enabled = enabled
        if enabled {
            requestIfNeeded()
            manager.startUpdatingLocation()
            manager.startMonitoringSignificantLocationChanges()
            armGeofences()
        } else {
            manager.stopUpdatingLocation()
            manager.stopMonitoringSignificantLocationChanges()
            disarmGeofences()
        }
    }

    func requestOneShot() {
        requestOneShot(timeout: 10) { [weak self] result in
            if case .failure(let error) = result {
                self?.onAlert?("Location unavailable", error.localizedDescription, false)
            }
        }
    }

    func requestOneShot(timeout: TimeInterval = 10, completion: @escaping (Result<CLLocation, Error>) -> Void) {
        guard enabled else {
            completion(.failure(NSError(domain: "LocationService", code: 1, userInfo: [NSLocalizedDescriptionKey: "location disabled"])))
            return
        }
        if status == .notDetermined { requestIfNeeded() }
        if status == .denied || status == .restricted || status == .notDetermined {
            completion(.failure(NSError(domain: "LocationService", code: 2, userInfo: [NSLocalizedDescriptionKey: "location permission denied"])))
            return
        }
        oneShotTimeout?.cancel()
        oneShotCompletion = completion
        let work = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.oneShotCompletion else { return }
            self.oneShotCompletion = nil
            pending(.failure(NSError(domain: "LocationService", code: 3, userInfo: [NSLocalizedDescriptionKey: "location timeout"])))
        }
        oneShotTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
        manager.requestLocation()
    }

    private func finishOneShot(_ result: Result<CLLocation, Error>) {
        oneShotTimeout?.cancel(); oneShotTimeout = nil
        guard let c = oneShotCompletion else { return }
        oneShotCompletion = nil
        c(result)
    }

    private func emit(_ l: CLLocation, stale: Bool = false) {
        let speed = l.speed.isFinite ? max(0, l.speed) : 0
        let heading = l.course.isFinite ? l.course : 0
        let acc = l.horizontalAccuracy.isFinite ? l.horizontalAccuracy : -1
        onLocation?(["type": "loc", "lat": l.coordinate.latitude, "lon": l.coordinate.longitude,
                     "acc": acc, "speed": speed, "heading": heading,
                     "t": l.timestamp.timeIntervalSince1970, "stale": stale])
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard enabled, let l = locations.last else { return }
        emit(l)
        finishOneShot(.success(l))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard enabled else { return }
        Diag.shared.log("location failed: \(error.localizedDescription)")
        finishOneShot(.failure(error))
        onAlert?("Location unavailable", error.localizedDescription, false)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Diag.shared.log("location auth status=\(manager.authorizationStatus.rawValue)")
        if enabled && manager.authorizationStatus != .denied && manager.authorizationStatus != .restricted {
            manager.startUpdatingLocation()
            manager.startMonitoringSignificantLocationChanges()
        }
    }

    func setGeofences(_ fences: [(id: String, lat: Double, lon: Double, radius: Double)]) {
        disarmGeofences()
        guard geofencesEnabled else { return }
        for f in fences {
            let c = CLLocationCoordinate2D(latitude: f.lat, longitude: f.lon)
            let region = CLCircularRegion(center: c, radius: max(50, f.radius), identifier: f.id)
            region.notifyOnEntry = true
            region.notifyOnExit = true
            manager.startMonitoring(for: region)
        }
    }

    private func armGeofences() {
        if !geofencesEnabled { return }
        for r in manager.monitoredRegions { manager.startMonitoring(for: r) }
    }

    private func disarmGeofences() {
        for r in manager.monitoredRegions { manager.stopMonitoring(for: r) }
    }

    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        onAlert?("Geofence entered", region.identifier, true)
        Diag.shared.log("geofence enter \(region.identifier)")
    }

    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        onAlert?("Geofence exited", region.identifier, true)
        Diag.shared.log("geofence exit \(region.identifier)")
    }
}
