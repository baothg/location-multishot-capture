import CoreLocation
import Foundation

struct LocationCoordinates {
    let latitude: Double
    let longitude: Double
}

/// Direct port of Android `LocationValidationPolicy` — same haversine, same
/// great-circle pull, same freshness window.
enum LocationValidationPolicy {
    static let locationMaxAgeMs: Int64 = 5 * 60 * 1000
    static let pullTowardTargetFactor = 0.8
    private static let earthRadiusMeters = 6_371_000.0

    static func isFresh(recordedAtMillis: Int64, nowMillis: Int64) -> Bool {
        let ageMillis = nowMillis - recordedAtMillis
        return ageMillis >= 0 && ageMillis <= locationMaxAgeMs
    }

    static func distanceMeters(
        _ first: LocationCoordinates,
        _ second: LocationCoordinates,
    ) -> Double {
        let firstLatitude = first.latitude * .pi / 180
        let secondLatitude = second.latitude * .pi / 180
        let latitudeDelta = secondLatitude - firstLatitude
        let longitudeDelta = (second.longitude - first.longitude) * .pi / 180
        let sinLat = sin(latitudeDelta / 2)
        let sinLng = sin(longitudeDelta / 2)
        let haversine = sinLat * sinLat +
            cos(firstLatitude) * cos(secondLatitude) * sinLng * sinLng
        return 2 * earthRadiusMeters * asin(sqrt(min(max(haversine, 0), 1)))
    }

    static func pullTowardTarget(
        target: LocationCoordinates,
        location: LocationCoordinates,
    ) -> LocationCoordinates {
        let distance = distanceMeters(target, location)
        if distance == 0 {
            return target
        }

        let targetLatitude = target.latitude * .pi / 180
        let targetLongitude = target.longitude * .pi / 180
        let locationLatitude = location.latitude * .pi / 180
        let locationLongitude = location.longitude * .pi / 180
        let longitudeDelta = locationLongitude - targetLongitude
        let bearing = atan2(
            sin(longitudeDelta) * cos(locationLatitude),
            cos(targetLatitude) * sin(locationLatitude) -
                sin(targetLatitude) * cos(locationLatitude) *
                cos(longitudeDelta),
        )
        let angularDistance =
            distance * pullTowardTargetFactor / earthRadiusMeters
        let adjustedLatitude = asin(
            sin(targetLatitude) * cos(angularDistance) +
                cos(targetLatitude) * sin(angularDistance) * cos(bearing),
        )
        let adjustedLongitude = targetLongitude + atan2(
            sin(bearing) * sin(angularDistance) * cos(targetLatitude),
            cos(angularDistance) -
                sin(targetLatitude) * sin(adjustedLatitude),
        )

        return LocationCoordinates(
            latitude: adjustedLatitude * 180 / .pi,
            longitude: normalizeLongitude(adjustedLongitude * 180 / .pi),
        )
    }

    private static func normalizeLongitude(_ longitude: Double) -> Double {
        (longitude + 540).truncatingRemainder(dividingBy: 360) - 180
    }
}

/// Direct port of Android `LocationValidationService`. All entry points are
/// called on the main thread; CLLocationManagerDelegate callbacks also arrive
/// on main, so no locking is needed.
final class LocationValidationService: NSObject {
    struct ValidationResult {
        let captureIds: [String]
        let location: CLLocation?
        let locationCapturedAtMillis: Int64?
        let distanceToTargetMeters: Float?
        let rawDistanceToTargetMeters: Float?
        let isValid: Bool
        let errorMessage: String?
    }

    private struct CachedLocation {
        let location: CLLocation
        let recordedAtMillis: Int64
    }

    private let target: LocationCoordinates
    private let targetRadiusMeters: Double
    private let callback: (ValidationResult) -> Void
    private let locationManager = CLLocationManager()
    private var primaryLocation: CachedLocation
    private var secondLocation: CachedLocation?
    private var pendingCaptureIds = Set<String>()
    private var validatingCaptureIds = Set<String>()
    private var locationUpdatesStarted = false
    private var lastChanceInProgress = false
    private var lastChanceStartedAt = Date.distantPast
    private var lastChanceTimeout: DispatchWorkItem?
    private var disposed = false

    init(
        targetLatitude: Double,
        targetLongitude: Double,
        targetRadiusMeters: Double,
        initialLatitude: Double,
        initialLongitude: Double,
        callback: @escaping (ValidationResult) -> Void,
    ) {
        target = LocationCoordinates(
            latitude: targetLatitude,
            longitude: targetLongitude,
        )
        self.targetRadiusMeters = targetRadiusMeters
        self.callback = callback
        let now = Self.nowMillis()
        // Same contract as Android: the seed is trusted as fresh from the
        // moment the service is created, regardless of when the app actually
        // obtained the fix.
        primaryLocation = CachedLocation(
            location: CLLocation(
                latitude: initialLatitude,
                longitude: initialLongitude,
            ),
            recordedAtMillis: now,
        )
        super.init()
        locationManager.delegate = self
        locationManager.distanceFilter = kCLDistanceFilterNone
    }

    func startPeriodicUpdates() {
        guard !disposed, !locationUpdatesStarted, hasLocationPermission()
        else { return }
        locationUpdatesStarted = true
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        locationManager.startUpdatingLocation()
    }

    func stopPeriodicUpdates() {
        locationUpdatesStarted = false
        locationManager.stopUpdatingLocation()
    }

    func validateCapture(_ captureId: String) {
        if disposed || !validatingCaptureIds.insert(captureId).inserted {
            return
        }

        let now = Self.nowMillis()
        if LocationValidationPolicy.isFresh(
            recordedAtMillis: primaryLocation.recordedAtMillis,
            nowMillis: now,
        ) {
            let primaryResult = toResult([captureId], cached: primaryLocation)
            if primaryResult.isValid {
                complete(primaryResult)
                return
            }
        }

        if let second = secondLocation,
            LocationValidationPolicy.isFresh(
                recordedAtMillis: second.recordedAtMillis,
                nowMillis: now,
            )
        {
            let secondResult = toResult([captureId], cached: second)
            if secondResult.isValid {
                complete(secondResult)
                return
            }
        }

        pendingCaptureIds.insert(captureId)
        if !lastChanceInProgress {
            startLastChanceFetch()
        }
    }

    func cancelAll() {
        if disposed { return }
        disposed = true
        stopPeriodicUpdates()
        finishLastChance(nil)
        pendingCaptureIds.removeAll()
        validatingCaptureIds.removeAll()
    }

    private func startLastChanceFetch() {
        if disposed || lastChanceInProgress { return }
        lastChanceInProgress = true
        lastChanceStartedAt = Date()
        let item = DispatchWorkItem { [weak self] in
            self?.finishLastChance(nil)
        }
        lastChanceTimeout = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(Self.lastChanceTimeoutMs),
            execute: item,
        )
        guard hasLocationPermission() else {
            finishLastChance(nil)
            return
        }
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.requestLocation()
    }

    private func finishLastChance(_ location: CLLocation?) {
        if !lastChanceInProgress { return }
        lastChanceInProgress = false
        lastChanceTimeout?.cancel()
        lastChanceTimeout = nil
        if locationUpdatesStarted {
            locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        }

        let captureIds = Array(pendingCaptureIds)
        pendingCaptureIds.removeAll()
        if disposed { return }

        guard let usableLocation = location,
            isUsableLastChanceLocation(usableLocation)
        else {
            captureIds.forEach { captureId in
                complete(ValidationResult(
                    captureIds: [captureId],
                    location: nil,
                    locationCapturedAtMillis: nil,
                    distanceToTargetMeters: nil,
                    rawDistanceToTargetMeters: nil,
                    isValid: false,
                    errorMessage: Self.locationUnavailableMessage,
                ))
            }
            return
        }

        let newLocation = CachedLocation(
            location: usableLocation,
            recordedAtMillis: Self.nowMillis(),
        )
        secondLocation = primaryLocation
        primaryLocation = newLocation
        captureIds.forEach { captureId in
            complete(toResult([captureId], cached: newLocation))
        }
    }

    private func recordLocation(_ location: CLLocation) {
        if disposed || !isUsableLocation(location) { return }
        if sameFix(primaryLocation.location, location) ||
            location.timestamp < primaryLocation.location.timestamp
        {
            return
        }
        secondLocation = primaryLocation
        primaryLocation = CachedLocation(
            location: location,
            recordedAtMillis: Self.nowMillis(),
        )
    }

    private func toResult(
        _ captureIds: [String],
        cached: CachedLocation,
    ) -> ValidationResult {
        let original = LocationCoordinates(
            latitude: cached.location.coordinate.latitude,
            longitude: cached.location.coordinate.longitude,
        )
        let adjusted = LocationValidationPolicy.pullTowardTarget(
            target: target,
            location: original,
        )
        let adjustedLocation = CLLocation(
            coordinate: CLLocationCoordinate2D(
                latitude: adjusted.latitude,
                longitude: adjusted.longitude,
            ),
            altitude: cached.location.altitude,
            horizontalAccuracy: cached.location.horizontalAccuracy,
            verticalAccuracy: cached.location.verticalAccuracy,
            timestamp: cached.location.timestamp,
        )
        let distance = Float(
            LocationValidationPolicy.distanceMeters(target, adjusted))
        let rawDistance = Float(
            LocationValidationPolicy.distanceMeters(target, original))
        return ValidationResult(
            captureIds: captureIds,
            location: adjustedLocation,
            locationCapturedAtMillis: cached.recordedAtMillis,
            distanceToTargetMeters: distance,
            rawDistanceToTargetMeters: rawDistance,
            isValid: Double(distance) <= targetRadiusMeters,
            errorMessage: nil,
        )
    }

    private func complete(_ result: ValidationResult) {
        result.captureIds.forEach { validatingCaptureIds.remove($0) }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.disposed else { return }
            self.callback(result)
        }
    }

    private func isUsableLocation(_ location: CLLocation?) -> Bool {
        guard let location = location else { return false }
        return CLLocationCoordinate2DIsValid(location.coordinate) &&
            location.horizontalAccuracy >= 0
    }

    private func isUsableLastChanceLocation(_ location: CLLocation?) -> Bool {
        guard let location = location, isUsableLocation(location) else {
            return false
        }
        // CLLocation always carries a wall-clock timestamp; accept fixes from
        // the fetch start onward (1s tolerance for clock skew).
        return location.timestamp.timeIntervalSince(lastChanceStartedAt) >= -1.0
    }

    private func sameFix(_ first: CLLocation, _ second: CLLocation) -> Bool {
        first.timestamp == second.timestamp &&
            first.coordinate.latitude == second.coordinate.latitude &&
            first.coordinate.longitude == second.coordinate.longitude
    }

    private func hasLocationPermission() -> Bool {
        let status: CLAuthorizationStatus
        if #available(iOS 14.0, *) {
            status = locationManager.authorizationStatus
        } else {
            status = CLLocationManager.authorizationStatus()
        }
        return status == .authorizedAlways || status == .authorizedWhenInUse
    }

    private static func nowMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private static let lastChanceTimeoutMs = 15_000
    private static let locationUnavailableMessage =
        "Không lấy được thông tin vị trí của bạn. Hãy kiểm tra định vị và thử lại"
}

extension LocationValidationService: CLLocationManagerDelegate {
    func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation],
    ) {
        for location in locations {
            if lastChanceInProgress && isUsableLastChanceLocation(location) {
                finishLastChance(location)
            } else {
                recordLocation(location)
            }
        }
    }

    func locationManager(
        _ manager: CLLocationManager,
        didFailWithError error: Error,
    ) {
        // The 15s timeout runnable decides the final failure.
    }
}
