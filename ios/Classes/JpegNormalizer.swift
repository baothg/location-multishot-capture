import UIKit

struct NormalizedImage {
    let data: Data
    let width: Int
    let height: Int
    let orientation: Int
}

/// iOS equivalent of Android `JpegNormalizer`: decode the JPEG honouring its
/// EXIF orientation, render upright pixels and re-encode at max quality so the
/// output `orientation` is always 0 like the Android path.
enum JpegNormalizer {
    static func normalize(_ data: Data) -> NormalizedImage {
        guard let image = UIImage(data: data), let cgImage = image.cgImage else {
            return NormalizedImage(data: data, width: 0, height: 0, orientation: 0)
        }
        if image.imageOrientation == .up {
            return NormalizedImage(
                data: data,
                width: cgImage.width,
                height: cgImage.height,
                orientation: 0,
            )
        }
        // `image.size` is the logical size — already transposed by EXIF for
        // 90°/270° orientations. Rendering into cgImage dimensions (which are
        // never transposed) squashes the content into the wrong aspect.
        let renderSize = image.size
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: renderSize, format: format)
            .image { _ in
                image.draw(in: CGRect(origin: .zero, size: renderSize))
            }
        guard let jpeg = rendered.jpegData(compressionQuality: 1.0) else {
            return NormalizedImage(
                data: data,
                width: cgImage.width,
                height: cgImage.height,
                orientation: 0,
            )
        }
        return NormalizedImage(
            data: jpeg,
            width: Int(rendered.size.width),
            height: Int(rendered.size.height),
            orientation: 0,
        )
    }
}
