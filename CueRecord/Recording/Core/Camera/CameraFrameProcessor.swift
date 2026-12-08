import CoreGraphics
import CoreImage
import CoreVideo
import Foundation

enum CameraFrameProcessor {
    static func mirroredVisibleImage(from pixelBuffer: CVPixelBuffer) -> (image: CIImage, extent: CGRect) {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let cropRect = visibleContentRect(in: pixelBuffer, imageExtent: ciImage.extent)
        let sourceImage = ciImage.cropped(to: cropRect)
        let normalizedImage = sourceImage.transformed(
            by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY)
        )
        let normalizedExtent = CGRect(origin: .zero, size: cropRect.size)

        let flippedImage = normalizedImage.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
        let mirroredImage = flippedImage.transformed(
            by: CGAffineTransform(translationX: normalizedExtent.width, y: 0)
        )

        return (mirroredImage, normalizedExtent)
    }

    static func evenDimensions(for size: CGSize) -> (width: Int, height: Int) {
        let width = max(2, Int(size.width.rounded(.down)) / 2 * 2)
        let height = max(2, Int(size.height.rounded(.down)) / 2 * 2)
        return (width, height)
    }

    // MARK: - Fixed crop for full frame recordings

    /// The mirrored picture `mirroredVisibleImage(from:)` produces, with a crop chosen by the caller
    /// instead of one detected again on every frame.
    static func mirroredImage(from pixelBuffer: CVPixelBuffer, cropRect: CGRect) -> (image: CIImage, extent: CGRect) {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let requestedRect = cropRect.intersection(ciImage.extent)
        let sourceRect = requestedRect.isNull || requestedRect.isEmpty ? ciImage.extent : requestedRect
        let normalizedImage = ciImage
            .cropped(to: sourceRect)
            .transformed(by: CGAffineTransform(translationX: -sourceRect.minX, y: -sourceRect.minY))
        let normalizedExtent = CGRect(origin: .zero, size: sourceRect.size)
        let mirroredImage = normalizedImage
            .transformed(by: CGAffineTransform(scaleX: -1, y: 1))
            .transformed(by: CGAffineTransform(translationX: normalizedExtent.width, y: 0))

        return (mirroredImage, normalizedExtent)
    }

    /// Content rect to keep for a whole take, in Core Image coordinates.
    ///
    /// `mirroredVisibleImage(from:)` looks for black edges on every frame. That suits the small overlay,
    /// but a full frame recording would zoom in whenever an edge of the picture went dark. This variant is
    /// meant to be called once per take and only trims bars that look like real letterboxing: the same
    /// size on opposite edges and a flat black. Anything else keeps the whole frame.
    static func stableContentRect(in pixelBuffer: CVPixelBuffer) -> CGRect {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)

        guard width > 0, height > 0,
              let detectedRect = detectNonBlackContentRect(in: pixelBuffer) else {
            return fullRect
        }

        // detectNonBlackContentRect works in buffer rows, where y grows downwards.
        let left = Int(detectedRect.minX)
        let right = width - Int(detectedRect.maxX)
        let top = Int(detectedRect.minY)
        let bottom = height - Int(detectedRect.maxY)
        let sampleStep = max(1, min(width, height) / 120)

        func isMatchingPair(_ first: Int, _ second: Int, dimension: Int) -> Bool {
            // Each bar must be wide enough to leave something to verify once the uncertain edge is skipped.
            guard first >= 2 * sampleStep, second >= 2 * sampleStep else { return false }
            return abs(first - second) <= max(2 * sampleStep, dimension / 100)
        }

        // The detected edge can sit up to one sample step inside a bar, so that margin is not checked.
        let trimsColumns = isMatchingPair(left, right, dimension: width)
            && isFlatBlack(in: pixelBuffer, columns: 0..<(left - sampleStep), rows: 0..<height, step: sampleStep)
            && isFlatBlack(in: pixelBuffer, columns: (width - right + sampleStep)..<width, rows: 0..<height, step: sampleStep)
        let trimsRows = isMatchingPair(top, bottom, dimension: height)
            && isFlatBlack(in: pixelBuffer, columns: 0..<width, rows: 0..<(top - sampleStep), step: sampleStep)
            && isFlatBlack(in: pixelBuffer, columns: 0..<width, rows: (height - bottom + sampleStep)..<height, step: sampleStep)

        let trimLeft = trimsColumns ? left : 0
        let trimRight = trimsColumns ? right : 0
        let trimTop = trimsRows ? top : 0
        let trimBottom = trimsRows ? bottom : 0
        let contentWidth = width - trimLeft - trimRight
        let contentHeight = height - trimTop - trimBottom

        guard contentWidth >= 2, contentHeight >= 2 else { return fullRect }

        // Core Image puts the origin at the bottom left.
        return CGRect(x: trimLeft, y: trimBottom, width: contentWidth, height: contentHeight)
    }

    /// True when every sampled pixel of the region is black and the region has no visible texture.
    private static func isFlatBlack(
        in pixelBuffer: CVPixelBuffer,
        columns: Range<Int>,
        rows: Range<Int>,
        step: Int
    ) -> Bool {
        guard !columns.isEmpty, !rows.isEmpty,
              CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return false
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return false }

        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let maximumBrightness = 18
        let maximumSpread = 6
        var darkest = Int.max
        var brightest = Int.min

        for y in stride(from: rows.lowerBound, to: rows.upperBound, by: max(1, step)) {
            for x in stride(from: columns.lowerBound, to: columns.upperBound, by: max(1, step)) {
                let offset = y * bytesPerRow + x * 4
                let blue = Int(bytes[offset])
                let green = Int(bytes[offset + 1])
                let red = Int(bytes[offset + 2])
                darkest = min(darkest, blue, green, red)
                brightest = max(brightest, blue, green, red)

                if brightest > maximumBrightness || brightest - darkest > maximumSpread {
                    return false
                }
            }
        }

        return brightest >= darkest
    }

    private static func visibleContentRect(in pixelBuffer: CVPixelBuffer, imageExtent: CGRect) -> CGRect {
        guard let detectedRect = detectNonBlackContentRect(in: pixelBuffer) else {
            return imageExtent
        }

        let horizontalTrim = detectedRect.minX + imageExtent.width - detectedRect.maxX
        let verticalTrim = detectedRect.minY + imageExtent.height - detectedRect.maxY
        let horizontalTrimThreshold = max(2, imageExtent.width * 0.005)
        let verticalTrimThreshold = max(2, imageExtent.height * 0.005)
        let hasMeaningfulTrim = horizontalTrim > horizontalTrimThreshold || verticalTrim > verticalTrimThreshold

        guard hasMeaningfulTrim else {
            return imageExtent
        }

        return detectedRect.intersection(imageExtent)
    }

    private static func detectNonBlackContentRect(in pixelBuffer: CVPixelBuffer) -> CGRect? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        guard width > 0, height > 0 else { return nil }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return CGRect(x: 0, y: 0, width: width, height: height)
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let sampleStep = max(1, min(width, height) / 120)
        let brightnessThreshold = 18
        let minimumBrightSampleRatio = 0.02

        func isBrightPixel(x: Int, y: Int) -> Bool {
            let offset = y * bytesPerRow + x * 4
            let blue = Int(bytes[offset])
            let green = Int(bytes[offset + 1])
            let red = Int(bytes[offset + 2])
            return max(red, green, blue) > brightnessThreshold
        }

        func rowHasContent(_ y: Int) -> Bool {
            var brightSamples = 0
            var totalSamples = 0

            for x in stride(from: 0, to: width, by: sampleStep) {
                totalSamples += 1
                if isBrightPixel(x: x, y: y) {
                    brightSamples += 1
                }
            }

            guard totalSamples > 0 else { return false }
            return Double(brightSamples) / Double(totalSamples) > minimumBrightSampleRatio
        }

        func columnHasContent(_ x: Int, top: Int, bottom: Int) -> Bool {
            var brightSamples = 0
            var totalSamples = 0

            for y in stride(from: top, through: bottom, by: sampleStep) {
                totalSamples += 1
                if isBrightPixel(x: x, y: y) {
                    brightSamples += 1
                }
            }

            guard totalSamples > 0 else { return false }
            return Double(brightSamples) / Double(totalSamples) > minimumBrightSampleRatio
        }

        var top = 0
        while top < height && !rowHasContent(top) {
            top += sampleStep
        }

        var bottom = height - 1
        while bottom > top && !rowHasContent(bottom) {
            bottom -= sampleStep
        }

        guard top < bottom else {
            return CGRect(x: 0, y: 0, width: width, height: height)
        }

        var left = 0
        while left < width && !columnHasContent(left, top: top, bottom: bottom) {
            left += sampleStep
        }

        var right = width - 1
        while right > left && !columnHasContent(right, top: top, bottom: bottom) {
            right -= sampleStep
        }

        guard left < right else {
            return CGRect(x: 0, y: 0, width: width, height: height)
        }

        let minX = max(0, left)
        let minY = max(0, top)
        let maxX = min(width, right + 1)
        let maxY = min(height, bottom + 1)

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
