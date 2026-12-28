import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PasteboardImage {
    private static let byteLimit = 50_000_000
    private static let pixelLimit = 100_000_000

    /// The image as a PNG. A PNG stays as it is. Nil when it is too large, which is checked before anything is
    /// decoded, or when its header is broken. A PNG with damaged pixels is kept: only decoding all of it would
    /// tell, the status that ImageIO gives does not.
    static func png(from data: Data) -> Data? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let isPNG = CGImageSourceGetType(source) as String? == UTType.png.identifier
        guard !isPNG || data.count <= byteLimit else { return nil }

        // A TIFF can hold the same image in several sizes.
        let versions = (0..<min(CGImageSourceGetCount(source), 32)).compactMap { Version(source, $0) }
        guard let best = versions.max(by: { $0.pixels < $1.pixels }), best.pixels <= pixelLimit else { return nil }
        if isPNG { return data }

        guard let image = best.decode(source) else { return nil }
        let png = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(target, image, best.resolution as CFDictionary)
        guard CGImageDestinationFinalize(target), png.length <= byteLimit else { return nil }
        return png as Data
    }

    /// One image of a file, as its header describes it.
    private struct Version {
        let index: Int
        let width: Int
        let height: Int
        let pixels: Int
        let isTurned: Bool
        /// Without it, a Retina screenshot would be pasted at twice its size.
        let resolution: [CFString: Any]

        init?(_ source: CGImageSource, _ index: Int) {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
            let (pixels, isTooMany) = width.multipliedReportingOverflow(by: height)
            self.index = index
            self.width = width
            self.height = height
            self.pixels = isTooMany ? .max : pixels
            isTurned = (properties[kCGImagePropertyOrientation] as? Int ?? 1) != 1
            resolution = properties.filter { [kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight].contains($0.key) }
        }

        func decode(_ source: CGImageSource) -> CGImage? {
            guard isTurned else { return CGImageSourceCreateImageAtIndex(source, index, nil) }
            // The only way ImageIO applies the orientation. It is not scaled.
            return CGImageSourceCreateThumbnailAtIndex(source, index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            ] as CFDictionary)
        }
    }
}
