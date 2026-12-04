import CoreImage
import CoreVideo
import ImageIO

/// 解码帧只读，旋转结果在交给播放器前由此 actor 独占写入。
nonisolated struct PictureInPictureFrame: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

actor PictureInPictureFrameRotation {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero

    func rotate(_ frame: PictureInPictureFrame, degrees: Int) -> PictureInPictureFrame? {
        let orientation: CGImagePropertyOrientation = switch degrees {
        case -90: .left
        case 90: .right
        case 180: .down
        default: .up
        }
        let image = CIImage(cvPixelBuffer: frame.buffer).oriented(orientation)
        let extent = image.extent
        if poolSize != extent.size || pool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: Int(extent.width),
                kCVPixelBufferHeightKey as String: Int(extent.height),
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created) == kCVReturnSuccess else {
                return nil
            }
            pool = created
            poolSize = extent.size
        }
        guard let pool else { return nil }

        let allocation: [String: Int] = [kCVPixelBufferPoolAllocationThresholdKey as String: 6]
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, allocation as CFDictionary, &buffer)
                == kCVReturnSuccess, let buffer else { return nil }
        let output = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        context.render(output, to: buffer, bounds: CGRect(origin: .zero, size: extent.size),
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return PictureInPictureFrame(buffer: buffer)
    }
}
