import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// Turns files the user picked, dropped or pasted into what WhatsApp
/// expects: photos as JPEG (at most 2560 px) with a small thumbnail, videos
/// as MP4, everything else as a document. Copies go to a temporary folder.
enum Attachments {
    static var folder: URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tappo-send", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// WhatsApp's limit for videos sent as videos; larger ones go as documents.
    private static let maxVideoBytes = 100 * 1024 * 1024

    static func prepare(_ url: URL, caption: String?) async -> OutgoingMedia? {
        let type = UTType(filenameExtension: url.pathExtension.lowercased()) ?? .data
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if type.conforms(to: .image), !type.conforms(to: .gif), let media = image(url, caption: caption) {
            return media
        }
        if type.conforms(to: .gif), size <= maxVideoBytes, let media = await gif(url, caption: caption) {
            return media
        }
        if type.conforms(to: .movie), size <= maxVideoBytes, let media = await video(url, type: type, caption: caption) {
            return media
        }
        return OutgoingMedia(
            path: url.path,
            kind: .document,
            mimetype: type.preferredMIMEType ?? "application/octet-stream",
            fileName: url.lastPathComponent,
            caption: caption,
            thumbnailJpeg: nil,
            width: 0,
            height: 0,
            seconds: 0,
            gif: false,
            waveform: nil
        )
    }

    /// Saves pasted image data (PNG or TIFF) so it can be sent like a file.
    static func save(pasted data: Data) -> URL? {
        let url = folder.appendingPathComponent(UUID().uuidString + ".png")
        guard let rep = NSBitmapImageRep(data: data),
              let png = rep.representation(using: .png, properties: [:]),
              (try? png.write(to: url)) != nil
        else { return nil }
        return url
    }

    private static func image(_ url: URL, caption: String?) -> OutgoingMedia? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 2560,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary),
              let jpeg = jpegData(cg, quality: 0.82)
        else { return nil }
        let out = folder.appendingPathComponent(UUID().uuidString + ".jpg")
        guard (try? jpeg.write(to: out)) != nil else { return nil }
        return OutgoingMedia(
            path: out.path,
            kind: .image,
            mimetype: "image/jpeg",
            fileName: nil,
            caption: caption,
            thumbnailJpeg: thumbnail(cg),
            width: UInt32(cg.width),
            height: UInt32(cg.height),
            seconds: 0,
            gif: false,
            waveform: nil
        )
    }

    private static func video(_ url: URL, type: UTType, caption: String?) async -> OutgoingMedia? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform),
              let duration = try? await asset.load(.duration)
        else { return nil }
        let size = natural.applying(transform)
        var file = url
        if !type.conforms(to: .mpeg4Movie) {
            // MOV and others: re-encoded to H.264 MP4, which every phone plays.
            let out = folder.appendingPathComponent(UUID().uuidString + ".mp4")
            guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1920x1080) else { return nil }
            session.outputURL = out
            session.outputFileType = .mp4
            session.shouldOptimizeForNetworkUse = true
            await session.export()
            guard session.status == .completed else { return nil }
            file = out
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 200, height: 200)
        let frame = try? await generator.image(at: .zero).image
        return OutgoingMedia(
            path: file.path,
            kind: .video,
            mimetype: "video/mp4",
            fileName: nil,
            caption: caption,
            thumbnailJpeg: frame.flatMap { thumbnail($0) },
            width: UInt32(abs(size.width)),
            height: UInt32(abs(size.height)),
            seconds: UInt32(max(1, duration.seconds.rounded())),
            gif: false,
            waveform: nil
        )
    }

    /// WhatsApp sends GIFs as short silent MP4s that loop: the frames are
    /// written with their own timing into an H.264 file.
    private static func gif(_ url: URL, caption: String?) async -> OutgoingMedia? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1, let first = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        // Even sides, at most 720 px: H.264 needs the first, phones are happy with the second.
        let scale = min(1, 720 / CGFloat(max(first.width, first.height)))
        let width = max(2, Int(CGFloat(first.width) * scale) & ~1)
        let height = max(2, Int(CGFloat(first.height) * scale) & ~1)
        let out = folder.appendingPathComponent(UUID().uuidString + ".mp4")
        guard let writer = try? AVAssetWriter(outputURL: out, fileType: .mp4) else { return nil }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
        var time = 0.0
        for i in 0..<count {
            guard let frame = CGImageSourceCreateImageAtIndex(source, i, nil) else { continue }
            while !input.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 2_000_000) }
            guard let pool = adaptor.pixelBufferPool else { break }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { break }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                       bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                       space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) {
                context.setFillColor(.white)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600))
            time += delay(source, i)
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: time, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else { return nil }
        return OutgoingMedia(
            path: out.path,
            kind: .video,
            mimetype: "video/mp4",
            fileName: nil,
            caption: caption,
            thumbnailJpeg: thumbnail(first),
            width: UInt32(width),
            height: UInt32(height),
            seconds: UInt32(max(1, time.rounded())),
            gif: true,
            waveform: nil
        )
    }

    /// A GIF frame's duration; browsers treat very short ones as 0.1 s.
    private static func delay(_ source: CGImageSource, _ index: Int) -> Double {
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let value = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
        return value < 0.02 ? 0.1 : value
    }

    /// The small blurry preview shown before the full photo downloads.
    private static func thumbnail(_ cg: CGImage) -> Data? {
        let scale = 100 / CGFloat(max(cg.width, cg.height))
        let w = max(1, Int(CGFloat(cg.width) * min(scale, 1)))
        let h = max(1, Int(CGFloat(cg.height) * min(scale, 1)))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage().flatMap { jpegData($0, quality: 0.6) }
    }

    private static func jpegData(_ cg: CGImage, quality: CGFloat) -> Data? {
        NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: quality])
    }
}
