import AVFoundation
import AudioToolbox
import Foundation

/// Records a voice note the way WhatsApp sends them: Opus, 48 kHz mono,
/// in an Ogg file. macOS encodes Opus only into CAF, so the packets are
/// then copied into Ogg pages here (no re-encoding).
@MainActor
final class VoiceRecorder: ObservableObject {
    static let shared = VoiceRecorder()

    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    /// Recent loudness, 0…1, for the live bars.
    @Published private(set) var levels: [Float] = []

    struct Recording {
        let url: URL
        let seconds: Double
        /// 64 samples, 0…100, as WhatsApp's voice note waveform.
        let waveform: Data
    }

    private var engine: AVAudioEngine?
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var cafURL: URL?
    private var started = Date()
    private var timer: Timer?
    private var allLevels: [Float] = []
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!

    /// Asks for the microphone the first time; false if refused.
    func start() async -> Bool {
        guard !isRecording else { return true }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { return false }
        default: return false
        }
        AudioCenter.shared.stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, let converter = AVAudioConverter(from: inputFormat, to: format) else { return false }
        let url = Attachments.folder.appendingPathComponent(UUID().uuidString + ".caf")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1]
        guard let file = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        else { return false }
        self.file = file
        self.converter = converter
        self.cafURL = url
        allLevels = []
        levels = []
        let target = format
        input.installTap(onBus: 0, bufferSize: 4800, format: inputFormat) { [weak self] buffer, _ in
            let ratio = target.sampleRate / inputFormat.sampleRate
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32)
            else { return }
            var fed = false
            converter.convert(to: out, error: nil) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            try? file.write(from: out)
            var peak: Float = 0
            if let data = out.floatChannelData?[0] {
                for i in 0..<Int(out.frameLength) { peak = max(peak, abs(data[i])) }
            }
            Task { @MainActor in self?.add(level: peak) }
        }
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            return false
        }
        self.engine = engine
        started = Date()
        elapsed = 0
        isRecording = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.elapsed = Date().timeIntervalSince(self.started)
                if self.elapsed > 15 * 60 { _ = self.stop() }  // a sane upper bound
            }
        }
        return true
    }

    private func add(level: Float) {
        // Speech sits well below full scale: a square root spreads it out.
        let value = min(1, sqrt(level) * 1.2)
        allLevels.append(value)
        levels.append(value)
        if levels.count > 40 { levels.removeFirst(levels.count - 40) }
    }

    /// Stops and returns the Ogg file, or nil if too short or it failed.
    func stop() -> Recording? {
        guard isRecording else { return nil }
        finish()
        guard let caf = cafURL else { return nil }
        defer { try? FileManager.default.removeItem(at: caf) }
        let seconds = elapsed
        guard seconds >= 1 else { return nil }
        let ogg = caf.deletingPathExtension().appendingPathExtension("ogg")
        guard (try? OggOpus.remux(caf: caf, to: ogg)) != nil else { return nil }
        return Recording(url: ogg, seconds: seconds, waveform: Self.waveform(allLevels))
    }

    func cancel() {
        guard isRecording else { return }
        finish()
        if let cafURL { try? FileManager.default.removeItem(at: cafURL) }
    }

    private func finish() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        file = nil  // closes the CAF
        converter = nil
        timer?.invalidate()
        timer = nil
        isRecording = false
    }

    private static func waveform(_ levels: [Float]) -> Data {
        guard !levels.isEmpty else { return Data(repeating: 0, count: 64) }
        var out = Data()
        for i in 0..<64 {
            let lo = i * levels.count / 64
            let hi = max(lo + 1, (i + 1) * levels.count / 64)
            let slice = levels[lo..<min(hi, levels.count)]
            let mean = slice.reduce(0, +) / Float(max(1, slice.count))
            out.append(UInt8(min(100, max(0, mean * 100))))
        }
        return out
    }
}

/// Copies Opus packets from a CAF file into an Ogg Opus file (RFC 7845).
enum OggOpus {
    enum Failure: Error { case read(OSStatus), format }

    static func remux(caf: URL, to ogg: URL) throws {
        var file: AudioFileID?
        var status = AudioFileOpenURL(caf as CFURL, .readPermission, 0, &file)
        guard status == noErr, let file else { throw Failure.read(status) }
        defer { AudioFileClose(file) }

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, &asbd)
        guard asbd.mFormatID == kAudioFormatOpus else { throw Failure.format }
        let framesPerPacket = UInt64(asbd.mFramesPerPacket == 0 ? 960 : asbd.mFramesPerPacket)
        let channels = UInt8(max(1, asbd.mChannelsPerFrame))

        var table = AudioFilePacketTableInfo()
        size = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
        let hasTable = AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &size, &table) == noErr
        let preSkip = UInt16(hasTable ? max(0, table.mPrimingFrames) : 312)

        var packetCount: UInt64 = 0
        size = UInt32(MemoryLayout<UInt64>.size)
        AudioFileGetProperty(file, kAudioFilePropertyAudioDataPacketCount, &size, &packetCount)
        var maxPacket: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        AudioFileGetProperty(file, kAudioFilePropertyMaximumPacketSize, &size, &maxPacket)
        maxPacket = max(maxPacket, 1500)

        var writer = OggWriter(serial: UInt32.random(in: 1...UInt32.max))
        // Identification header.
        var head = Data("OpusHead".utf8)
        head.append(1)
        head.append(channels)
        head.append(le: preSkip)
        head.append(le: UInt32(48000))
        head.append(le: UInt16(0))
        head.append(0)
        writer.page(packets: [head], granule: 0, flags: 0x02)
        var tags = Data("OpusTags".utf8)
        let vendor = Data("Tappo".utf8)
        tags.append(le: UInt32(vendor.count))
        tags.append(vendor)
        tags.append(le: UInt32(0))
        writer.page(packets: [tags], granule: 0, flags: 0)

        let total = hasTable && table.mNumberValidFrames > 0
            ? UInt64(table.mNumberValidFrames) + UInt64(preSkip)
            : packetCount * framesPerPacket
        var granule: UInt64 = 0
        var pending: [Data] = []
        var index: Int64 = 0
        let chunk: UInt32 = 50
        var buffer = [UInt8](repeating: 0, count: Int(maxPacket * chunk))
        var descriptions = [AudioStreamPacketDescription](repeating: .init(), count: Int(chunk))
        while UInt64(index) < packetCount {
            var bytes = UInt32(buffer.count)
            var packets = chunk
            status = AudioFileReadPacketData(file, false, &bytes, &descriptions, index, &packets, &buffer)
            guard status == noErr || status == kAudioFileEndOfFileError, packets > 0 else { break }
            for i in 0..<Int(packets) {
                let d = descriptions[i]
                pending.append(Data(buffer[Int(d.mStartOffset)..<Int(d.mStartOffset) + Int(d.mDataByteSize)]))
                granule += framesPerPacket
            }
            index += Int64(packets)
            let last = UInt64(index) >= packetCount
            writer.page(packets: pending, granule: last ? min(granule, total) : granule, flags: last ? 0x04 : 0)
            pending = []
        }
        try writer.data.write(to: ogg)
    }
}

private struct OggWriter {
    let serial: UInt32
    var sequence: UInt32 = 0
    var data = Data()

    init(serial: UInt32) { self.serial = serial }

    /// One page holding whole packets (each under 255 × 255 bytes).
    mutating func page(packets: [Data], granule: UInt64, flags: UInt8) {
        var lacing: [UInt8] = []
        for p in packets {
            var n = p.count
            while n >= 255 { lacing.append(255); n -= 255 }
            lacing.append(UInt8(n))
        }
        var page = Data("OggS".utf8)
        page.append(0)
        page.append(flags)
        page.append(le: granule)
        page.append(le: serial)
        page.append(le: sequence)
        page.append(le: UInt32(0))  // CRC, filled below
        page.append(UInt8(lacing.count))
        page.append(contentsOf: lacing)
        for p in packets { page.append(p) }
        let crc = Self.crc(page)
        page.replaceSubrange(22..<26, with: withUnsafeBytes(of: crc.littleEndian) { Data($0) })
        data.append(page)
        sequence += 1
    }

    private static let table: [UInt32] = (0..<256).map { i in
        var r = UInt32(i) << 24
        for _ in 0..<8 { r = (r & 0x8000_0000) != 0 ? (r << 1) ^ 0x04C1_1DB7 : r << 1 }
        return r
    }

    static func crc(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0
        for byte in data { crc = (crc << 8) ^ table[Int(((crc >> 24) ^ UInt32(byte)) & 0xFF)] }
        return crc
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(le value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
