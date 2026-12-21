import Foundation
import AVFoundation
import CoreGraphics
import CoreText
import CoreImage
import CoreVideo
import AppKit

@main
struct GenerateMedia {
    @MainActor
    static func main() async throws {
        // Render the same symbol/weight as the home screen, then fit its ink to the existing video bounds.
        let symbol = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 408, weight: .semibold))!
        let symbolImage = symbol.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        let width = symbolImage.width, height = symbolImage.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let inkBounds: CGRect = rgba.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                    bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(symbolImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            var minX = width, minY = height, maxX = -1, maxY = -1
            for y in 0..<height {
                for x in 0..<width where bytes[(y * width + x) * 4 + 3] > 0 {
                    minX = min(minX, x); minY = min(minY, y)
                    maxX = max(maxX, x); maxY = max(maxY, y)
                }
            }
            precondition(maxX >= minX && maxY >= minY, "System lightning must have visible pixels")
            return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        }
        let bolt = symbolImage.cropping(to: inkBounds)!
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("KeepAwakeStatic.png"))

        let staticURL = directory.appendingPathComponent("KeepAwakeStatic.mp4")
        guard let stillContext = CGContext(data: nil, width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else {
            throw NSError(domain: "Media", code: 13)
        }
        stillContext.scaleBy(x: 3, y: 3)
        drawFrame(in: stillContext, bolt: bolt, fill: 1)
        guard let stillImage = stillContext.makeImage() else { throw NSError(domain: "Media", code: 14) }
        try await writeVideo(to: staticURL, fps: 5, frameCount: 30, bitRate: 300_000) { _, context in
            context.draw(stillImage, in: CGRect(x: 0, y: 0, width: 960, height: 540))
        }
        try await validateVideo(at: staticURL, expectedFPS: 5, expectedFrames: 30,
                                samples: [(0.0, true, true), (1.4, true, true), (2.7, true, true)])

        let animatedURL = directory.appendingPathComponent("KeepAwake.mp4")
        try await writeVideo(to: animatedURL, fps: 60, frameCount: 360, bitRate: 6_000_000) { frame, context in
            context.scaleBy(x: 3, y: 3)
            let phase = Double(frame % 180) / 180
            drawFrame(in: context, bolt: bolt, fill: min(1, max(0, (phase - 0.10) / 0.75)))
        }
        try await validateVideo(at: animatedURL, expectedFPS: 60, expectedFrames: 360,
                                samples: [(0.0, false, false), (1.4, true, false), (2.7, true, true)])

        print("PASS: 6-second silent charging animation, 960×540, 60 fps, 360 encoded frames")
        print("PASS: 6-second silent static keep-awake video, 960×540, 5 fps, 30 encoded frames")
        print("PASS: decoded frames fill the lower lightning first, then the upper lightning")
        print("PASS: rounded system lightning retains the previous visible pixel bounds")
    }

    @MainActor
    private static func writeVideo(to url: URL, fps: Int, frameCount: Int, bitRate: Int,
                                   renderFrame: (Int, CGContext) -> Void) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 960,
            AVVideoHeightKey: 540,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps
            ]
        ])
        let attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32ARGB),
            size: CVImageSize(width: 960, height: 540),
            compatibility: [.cgImage, .cgBitmapContext]
        )
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        guard let pool = receiver.pixelBufferPool else { throw NSError(domain: "Media", code: 3) }
        for frame in 0..<frameCount {
            let pixel = try pool.makeMutablePixelBuffer()
            pixel.withUnsafeBuffer { rawPixel in
                CVPixelBufferLockBaseAddress(rawPixel, [])
                let context = CGContext(data: CVPixelBufferGetBaseAddress(rawPixel), width: 960, height: 540,
                                        bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(rawPixel),
                                        space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
                renderFrame(frame, context)
                CVPixelBufferUnlockBaseAddress(rawPixel, [])
            }
            try await receiver.append(CVReadOnlyPixelBuffer(pixel),
                                      with: CMTime(value: Int64(frame), timescale: CMTimeScale(fps)))
        }
        writer.endSession(atSourceTime: CMTime(seconds: 6, preferredTimescale: 600))
        receiver.finish()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? NSError(domain: "Media", code: 5) }
    }

    @MainActor
    private static func validateVideo(at url: URL, expectedFPS: Float, expectedFrames: Int,
                                      samples: [(Double, Bool, Bool)]) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard abs(duration.seconds - 6) < 0.1, tracks.count == 1 else { throw NSError(domain: "Media", code: 6) }
        let size = try await tracks[0].load(.naturalSize)
        guard size == CGSize(width: 960, height: 540) else { throw NSError(domain: "Media", code: 11) }
        let frameRate = try await tracks[0].load(.nominalFrameRate)
        guard abs(frameRate - expectedFPS) < 0.1 else { throw NSError(domain: "Media", code: 7) }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: nil)
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var count = 0
        var previous = CMTime.invalid
        while let sample = try await provider.next() {
            let time = sample.decodeTimeStamp
            if time.isValid && previous.isValid {
                guard time > previous else { throw NSError(domain: "Media", code: 9) }
            }
            previous = time
            count += sample.withUnsafeSampleBuffer { CMSampleBufferGetNumSamples($0) }
        }
        guard reader.status == .completed, count == expectedFrames else {
            throw reader.error ?? NSError(domain: "Media", code: 10, userInfo: [NSLocalizedDescriptionKey: "Expected \(expectedFrames) frames; found \(count), reader status \(reader.status.rawValue)"])
        }
        // Check decoded pixels so an inverted scan or missing fill cannot pass frame-count validation.
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let imageContext = CIContext()
        for (seconds, lowerFilled, upperFilled) in samples {
            let frame = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 60)).image
            let image = CIImage(cgImage: frame)
            for (x, y, expected) in [(159.0, 90.0, lowerFilled), (162.0, 126.0, upperFilled)] {
                var pixel = [UInt8](repeating: 0, count: 4)
                imageContext.render(image, toBitmap: &pixel, rowBytes: 4,
                                    bounds: CGRect(x: x * 3, y: y * 3, width: 1, height: 1),
                                    format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
                let filled = pixel[0] > 160 && pixel[1] > 60
                guard filled == expected else { throw NSError(domain: "Media", code: 12, userInfo: [NSLocalizedDescriptionKey: "Incorrect lightning fill at \(seconds)s, y=\(y)"]) }
            }
            if lowerFilled && upperFilled {
                var pixels = [UInt8](repeating: 0, count: 960 * 540 * 4)
                imageContext.render(image, toBitmap: &pixels, rowBytes: 960 * 4, bounds: image.extent,
                                    format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
                var minX = 960, maxX = -1, minY = 540, maxY = -1
                for index in stride(from: 0, to: pixels.count, by: 4) {
                    let r = Double(pixels[index]), g = Double(pixels[index + 1]), b = Double(pixels[index + 2])
                    if r > 160 && r > g * 1.2 && g > b * 1.2 {
                        let x = index / 4 % 960, y = index / 4 / 960
                        minX = min(minX, x); maxX = max(maxX, x)
                        minY = min(minY, y); maxY = max(maxY, y)
                    }
                }
                // Compare the decoded silhouette with the previous video's visible 131×231 pixel bounds.
                precondition(abs(minX - 418) <= 2 && abs(maxX - minX + 1 - 131) <= 2 && abs(maxY - minY + 1 - 231) <= 2,
                             "Lightning must retain its previous visible size after encoding")
            }
        }
    }

    private static func drawFrame(in context: CGContext, bolt: CGImage, fill: Double) {
        let boltRect = CGRect(x: 139, y: 69, width: 44, height: 77)
        context.setFillColor(CGColor(red: 0.10, green: 0.065, blue: 0.04, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        context.saveGState()
        context.interpolationQuality = .high
        context.clip(to: boltRect, mask: bolt)
        context.setFillColor(CGColor(red: 0.30, green: 0.22, blue: 0.15, alpha: 1))
        context.fill(boltRect)
        let height = boltRect.height * fill
        let edge = boltRect.minY + height
        context.setFillColor(CGColor(red: 1, green: 0.43, blue: 0.05, alpha: 1))
        context.fill(CGRect(x: boltRect.minX, y: boltRect.minY, width: boltRect.width, height: height))
        if fill > 0 && fill < 1 {
            context.setFillColor(CGColor(red: 1, green: 0.77, blue: 0.35, alpha: 1))
            context.fill(CGRect(x: 138, y: edge - 1.5, width: 46, height: 1.5))
        }
        context.restoreGState()
        let text = NSAttributedString(string: "PlugLit", attributes: [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 13, nil), NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.92, alpha: 1)])
        let line = CTLineCreateWithAttributedString(text)
        context.textPosition = CGPoint(x: (320 - CTLineGetTypographicBounds(line, nil, nil, nil)) / 2, y: 16)
        CTLineDraw(line, context)
    }
}
