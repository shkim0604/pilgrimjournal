import CoreLocation
import Foundation

struct CapturedEntryLocation: Equatable, Sendable {
    var name: String
    var latitude: Double
    var longitude: Double
}

@MainActor
final class EntryLocationService: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var authContinuation: CheckedContinuation<CLAuthorizationStatus, Never>?
    private var locationContinuation: CheckedContinuation<CLLocation?, Never>?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func captureCurrentLocation() async -> CapturedEntryLocation? {
        guard await ensureAuthorized() else { return nil }
        guard let location = await requestSingleLocation() else { return nil }
        let placeName = await reverseGeocode(location)
        let resolvedName =
            placeName
            ?? String(
                format: "%.4f, %.4f",
                location.coordinate.latitude,
                location.coordinate.longitude
            )
        return CapturedEntryLocation(
            name: resolvedName,
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude
        )
    }

    private func isAuthorizedStatus(_ status: CLAuthorizationStatus) -> Bool {
        #if os(iOS)
        status == .authorizedAlways || status == .authorizedWhenInUse
        #else
        status == .authorizedAlways
        #endif
    }

    private func ensureAuthorized() async -> Bool {
        let status = manager.authorizationStatus
        if isAuthorizedStatus(status) {
            return true
        }
        switch status {
        case .notDetermined:
            let updated = await withCheckedContinuation { continuation in
                authContinuation = continuation
                manager.requestWhenInUseAuthorization()
            }
            return isAuthorizedStatus(updated)
        case .denied, .restricted:
            return false
        default:
            return false
        }
    }

    private func requestSingleLocation() async -> CLLocation? {
        await withCheckedContinuation { continuation in
            locationContinuation = continuation
            manager.requestLocation()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self, let pending = self.locationContinuation else { return }
                self.locationContinuation = nil
                pending.resume(returning: nil)
            }
        }
    }

    private func reverseGeocode(_ location: CLLocation) async -> String? {
        let geocoder = CLGeocoder()
        guard let placemarks = try? await geocoder.reverseGeocodeLocation(location),
            let placemark = placemarks.first
        else { return nil }
        return Self.formatPlaceName(
            name: placemark.name,
            subLocality: placemark.subLocality,
            locality: placemark.locality,
            administrativeArea: placemark.administrativeArea,
            country: placemark.country
        )
    }

    nonisolated static func formatPlaceName(
        name: String?,
        subLocality: String?,
        locality: String?,
        administrativeArea: String?,
        country: String?
    ) -> String? {
        var parts: [String] = []
        for candidate in [administrativeArea, locality, subLocality] {
            guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                !trimmed.isEmpty,
                !parts.contains(trimmed)
            else { continue }
            parts.append(trimmed)
        }
        if parts.isEmpty,
            let fallback = name?.trimmingCharacters(in: .whitespacesAndNewlines),
            !fallback.isEmpty
        {
            parts.append(fallback)
        }
        if parts.isEmpty,
            let country = country?.trimmingCharacters(in: .whitespacesAndNewlines),
            !country.isEmpty
        {
            parts.append(country)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self, status != .notDetermined,
                let continuation = self.authContinuation
            else { return }
            self.authContinuation = nil
            continuation.resume(returning: status)
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation]
    ) {
        let latest = locations.last
        Task { @MainActor [weak self] in
            guard let self, let continuation = self.locationContinuation else { return }
            self.locationContinuation = nil
            continuation.resume(returning: latest)
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didFailWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            guard let self, let continuation = self.locationContinuation else { return }
            self.locationContinuation = nil
            continuation.resume(returning: nil)
        }
    }
}
