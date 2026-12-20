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
            seconds: 0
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
            seconds: 0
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
            seconds: UInt32(max(1, duration.seconds.rounded()))
        )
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
