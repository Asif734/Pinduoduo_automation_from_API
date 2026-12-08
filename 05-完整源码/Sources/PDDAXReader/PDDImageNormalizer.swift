import Foundation
import ImageIO

struct NormalizedPDDImage: Sendable {
    let data: Data
    let extensionName: String
    let mimeType: String
    let width: Int
    let height: Int
}

enum PDDImageNormalizer {
    static func prepareUpload(data: Data, mimeType: String, byteLimit: Int) -> NormalizedPDDImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }

        if data.count < byteLimit {
            let ext = mimeType == "image/png" ? "png" : mimeType == "image/webp" ? "webp" : "jpg"
            return .init(data: data, extensionName: ext, mimeType: mimeType, width: width, height: height)
        }

        var side = min(1600, max(width, height))
        let minimumSide = min(432, side)
        while true {
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side
            ] as CFDictionary
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
            for quality in [0.86, 0.68, 0.48] {
                let output = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil)
                else { return nil }
                CGImageDestinationAddImage(destination, image, [
                    kCGImageDestinationLossyCompressionQuality: quality,
                    kCGImageDestinationBackgroundColor: CGColor(gray: 1, alpha: 1)
                ] as CFDictionary)
                if CGImageDestinationFinalize(destination), output.length > 0, output.length < byteLimit {
                    return .init(data: output as Data, extensionName: "jpg", mimeType: "image/jpeg",
                                 width: image.width, height: image.height)
                }
            }
            if side == minimumSide { return nil }
            side = max(minimumSide, side * 3 / 4)
        }
    }

    static func normalize(data: Data, maximumBytes: Int) -> NormalizedPDDImage? {
        guard !data.isEmpty, data.count <= maximumBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width > 0, image.height > 0 else { return nil }

        let bytes = [UInt8](data.prefix(8))
        if bytes.count >= 3, bytes[0...2].elementsEqual([0xff, 0xd8, 0xff]) {
            return NormalizedPDDImage(
                data: data, extensionName: "jpg", mimeType: "image/jpeg",
                width: image.width, height: image.height
            )
        }
        if bytes == [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] {
            return NormalizedPDDImage(
                data: data, extensionName: "png", mimeType: "image/png",
                width: image.width, height: image.height
            )
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, "public.jpeg" as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        let converted = output as Data
        guard !converted.isEmpty, converted.count <= maximumBytes else { return nil }
        return NormalizedPDDImage(
            data: converted, extensionName: "jpg", mimeType: "image/jpeg",
            width: image.width, height: image.height
        )
    }
}
