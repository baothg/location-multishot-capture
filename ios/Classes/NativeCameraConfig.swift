import Foundation

/// Mirrors `NativeCameraConfig` on Android — parses the same method-channel
/// argument map produced by `CameraConfig.toMap()`.
struct NativeCameraConfig {
    let maxImages: Int
    let existingImageCount: Int
    let targetLatitude: Double?
    let targetLongitude: Double?
    let targetRadiusMeters: Double?
    let initialLatitude: Double?
    let initialLongitude: Double?
    let maxMegapixels: Int

    var remainingImageCount: Int { maxImages - existingImageCount }

    var hasLocationTarget: Bool {
        Self.isValidLatitude(targetLatitude) &&
            Self.isValidLongitude(targetLongitude) &&
            (targetRadiusMeters.map { $0.isFinite && $0 > 0 } ?? false)
    }

    var hasPartialTarget: Bool {
        !hasLocationTarget &&
            (targetLatitude != nil || targetLongitude != nil ||
                targetRadiusMeters != nil)
    }

    var hasValidInitialLocation: Bool {
        Self.isValidLatitude(initialLatitude) &&
            Self.isValidLongitude(initialLongitude)
    }

    var hasPartialInitialLocation: Bool {
        (initialLatitude == nil) != (initialLongitude == nil)
    }

    var isInvalid: Bool {
        remainingImageCount <= 0 || hasPartialTarget ||
            hasPartialInitialLocation ||
            (hasLocationTarget && !hasValidInitialLocation)
    }

    init(arguments: Any?) {
        let map = arguments as? [String: Any] ?? [:]
        maxImages = (map["maxImages"] as? NSNumber)?.intValue ?? 5
        existingImageCount =
            (map["existingImageCount"] as? NSNumber)?.intValue ?? 0
        maxMegapixels =
            (map["maxMegapixels"] as? NSNumber)?.intValue ?? Int.max
        targetLatitude = (map["targetLatitude"] as? NSNumber)?.doubleValue
        targetLongitude = (map["targetLongitude"] as? NSNumber)?.doubleValue
        targetRadiusMeters = (map["targetRadiusMeters"] as? NSNumber)?.doubleValue
        initialLatitude = (map["initialLatitude"] as? NSNumber)?.doubleValue
        initialLongitude = (map["initialLongitude"] as? NSNumber)?.doubleValue
    }

    private static func isValidLatitude(_ value: Double?) -> Bool {
        value.map { $0.isFinite && (-90.0...90.0).contains($0) } ?? false
    }

    private static func isValidLongitude(_ value: Double?) -> Bool {
        value.map { $0.isFinite && (-180.0...180.0).contains($0) } ?? false
    }
}
