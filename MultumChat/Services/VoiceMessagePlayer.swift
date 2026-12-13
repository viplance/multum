import AVFoundation
import CryptoKit
import Foundation
import SwiftUI

/// Extracts exact duration, PCM waveform amplitudes, and plays audio attachments
/// (including Telegram / WhatsApp `.ogg` / `.oga` Opus voice messages via Ogg→CAF remuxing).
@MainActor
public final class VoiceMessagePlayer: NSObject, ObservableObject {
    public static let shared = VoiceMessagePlayer()

    @Published public private(set) var activeAttachmentID: UUID?
    @Published public private(set) var isPlaying: Bool = false
    @Published public private(set) var currentTime: Double = 0
    @Published public private(set) var duration: Double = 0
    @Published public private(set) var durations: [UUID: Double] = [:]
    @Published public private(set) var waveforms: [UUID: [CGFloat]] = [:]
    @Published public var playedIDs: Set<UUID> = []
    @Published public var pendingAutoPlayID: UUID?
    @Published public private(set) var playbackError: String?

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var preloadingIDs: Set<UUID> = []
    private var playableURLCache: [UUID: URL] = [:]

    private override init() {
        super.init()
    }

    public func togglePlay(attachmentID: UUID, url: URL) {
        playbackError = nil

        if activeAttachmentID == attachmentID, let player {
            if isPlaying {
                player.pause()
                isPlaying = false
            } else {
                let total = max(duration, durations[attachmentID] ?? 0)
                if total > 0, currentTime >= max(0, total - 0.12) {
                    player.seek(to: .zero)
                    currentTime = 0
                }
                configureAudioSessionIfNeeded()
                player.play()
                isPlaying = true
                playedIDs.insert(attachmentID)
            }
            return
        }

        Task { [weak self] in
            await self?.startPlayback(attachmentID: attachmentID, sourceURL: url)
        }
    }

    public func seek(attachmentID: UUID, progress: Double) {
        let clamped = min(1, max(0, progress))
        guard activeAttachmentID == attachmentID, let player else { return }
        let total = max(duration, durations[attachmentID] ?? 0)
        guard total > 0 else { return }
        let targetSeconds = total * clamped
        let cmTime = CMTime(seconds: targetSeconds, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = targetSeconds
    }

    public func stop() {
        if let player, let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player?.pause()
        player = nil
        activeAttachmentID = nil
        isPlaying = false
        currentTime = 0
        duration = 0
    }

    public func preloadMetadata(attachmentID: UUID, url: URL) {
        if durations[attachmentID] != nil && waveforms[attachmentID] != nil {
            return
        }
        guard !preloadingIDs.contains(attachmentID) else { return }
        preloadingIDs.insert(attachmentID)

        Task { [weak self] in
            guard let self else { return }
            defer { self.preloadingIDs.remove(attachmentID) }

            let prepared = await self.resolvePlayableURL(attachmentID: attachmentID, sourceURL: url)
            guard let playableURL = prepared else { return }

            let asset = AVURLAsset(url: playableURL)
            if let cmDuration = try? await asset.load(.duration) {
                let seconds = CMTimeGetSeconds(cmDuration)
                if seconds.isFinite && seconds > 0 {
                    self.durations[attachmentID] = seconds
                    if self.activeAttachmentID == attachmentID && self.duration <= 0 {
                        self.duration = seconds
                    }
                }
            }

            if self.waveforms[attachmentID] == nil {
                let extracted = await Task.detached(priority: .utility) {
                    Self.extractWaveform(from: playableURL, barCount: 42)
                }.value
                if let extracted, !extracted.isEmpty {
                    self.waveforms[attachmentID] = extracted
                }
            }
        }
    }

    public func waveform(for attachmentID: UUID, barCount: Int = 42) -> [CGFloat] {
        if let cached = waveforms[attachmentID], cached.count == barCount {
            return cached
        }
        return Self.fallbackWaveform(for: attachmentID, barCount: barCount)
    }

    public func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "--:--" }
        let rounded = Int(seconds.rounded(.down))
        let mins = rounded / 60
        let secs = rounded % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    // MARK: - Playback Internals

    private func startPlayback(attachmentID: UUID, sourceURL: URL) async {
        stop()

        guard let playableURL = await resolvePlayableURL(attachmentID: attachmentID, sourceURL: sourceURL) else {
            playbackError = "Unsupported audio format"
            return
        }

        configureAudioSessionIfNeeded()

        let asset = AVURLAsset(url: playableURL)
        var resolvedDuration = durations[attachmentID] ?? 0
        if resolvedDuration <= 0, let cmDur = try? await asset.load(.duration) {
            let secs = CMTimeGetSeconds(cmDur)
            if secs.isFinite && secs > 0 {
                resolvedDuration = secs
                durations[attachmentID] = secs
            }
        }

        if waveforms[attachmentID] == nil {
            let extracted = await Task.detached(priority: .utility) {
                Self.extractWaveform(from: playableURL, barCount: 42)
            }.value
            if let extracted, !extracted.isEmpty {
                waveforms[attachmentID] = extracted
            }
        }

        let item = AVPlayerItem(asset: asset)
        let newPlayer = AVPlayer(playerItem: item)
        self.player = newPlayer
        self.activeAttachmentID = attachmentID
        self.currentTime = 0
        self.duration = resolvedDuration
        self.playedIDs.insert(attachmentID)

        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        self.timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.activeAttachmentID == attachmentID else { return }
                let secs = CMTimeGetSeconds(time)
                if secs.isFinite && secs >= 0 {
                    self.currentTime = secs
                }
                if self.duration <= 0, let itemDuration = newPlayer.currentItem?.duration {
                    let d = CMTimeGetSeconds(itemDuration)
                    if d.isFinite && d > 0 {
                        self.duration = d
                        self.durations[attachmentID] = d
                    }
                }
            }
        }

        self.endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeAttachmentID == attachmentID else { return }
                self.isPlaying = false
                self.currentTime = 0
                newPlayer.seek(to: .zero)
            }
        }

        newPlayer.play()
        self.isPlaying = true
    }

    func playableURL(attachmentID: UUID, sourceURL: URL) async -> URL? {
        await resolvePlayableURL(attachmentID: attachmentID, sourceURL: sourceURL)
    }

    private func resolvePlayableURL(attachmentID: UUID, sourceURL: URL) async -> URL? {
        if let cached = playableURLCache[attachmentID],
           FileManager.default.fileExists(atPath: cached.path)
        {
            return cached
        }
        let prepared = await Task.detached(priority: .userInitiated) {
            Self.preparePlayableURL(sourceURL: sourceURL, attachmentID: attachmentID)
        }.value
        if let prepared {
            playableURLCache[attachmentID] = prepared
        }
        return prepared
    }

    private func configureAudioSessionIfNeeded() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
        #endif
    }

    // MARK: - Nonisolated Audio Extraction & Ogg/Opus -> CAF Remuxing

    private nonisolated static func preparePlayableURL(sourceURL: URL, attachmentID: UUID) -> URL? {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else { return nil }
        let ext = sourceURL.pathExtension.lowercased()
        let isOgg = ["ogg", "oga", "opus"].contains(ext) || looksLikeOggFile(sourceURL)
        guard isOgg else {
            return sourceURL
        }

        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("multum-voice-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let digest = SHA256.hash(data: Data(sourceURL.path.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let cafURL = cacheDir.appendingPathComponent("\(attachmentID.uuidString)-\(digest).caf")
        if FileManager.default.fileExists(atPath: cafURL.path) {
            return cafURL
        }

        if let data = try? Data(contentsOf: sourceURL),
           let cafData = OggOpusToCAFRemuxer.remux(oggData: data)
        {
            do {
                try cafData.write(to: cafURL, options: .atomic)
                return cafURL
            } catch {
                return sourceURL
            }
        }
        return sourceURL
    }

    private nonisolated static func looksLikeOggFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 4) else { return false }
        return magic == Data("OggS".utf8)
    }

    private nonisolated static func extractWaveform(from url: URL, barCount: Int) -> [CGFloat]? {
        guard barCount > 0 else { return nil }
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset)
        else {
            return nil
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        var allBuckets: [Float] = []
        allBuckets.reserveCapacity(512)
        let chunkSize = 256
        var currentMax: Float = 0
        var sampleCounter = 0

        while reader.status == .reading, let sampleBuffer = output.copyNextSampleBuffer() {
            defer { CMSampleBufferInvalidate(sampleBuffer) }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var dataPointer: UnsafeMutablePointer<CChar>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &length,
                dataPointerOut: &dataPointer
            )
            guard status == kCMBlockBufferNoErr, let dataPointer, length >= 2 else { continue }

            let sampleCount = length / 2
            dataPointer.withMemoryRebound(to: Int16.self, capacity: sampleCount) { samples in
                for i in 0..<sampleCount {
                    let s = abs(Float(samples[i])) / Float(Int16.max)
                    if s > currentMax { currentMax = s }
                    sampleCounter += 1
                    if sampleCounter >= chunkSize {
                        allBuckets.append(currentMax)
                        currentMax = 0
                        sampleCounter = 0
                    }
                }
            }
        }
        if sampleCounter > 0 {
            allBuckets.append(currentMax)
        }
        guard !allBuckets.isEmpty else { return nil }

        var bars: [CGFloat] = []
        bars.reserveCapacity(barCount)
        let step = Double(allBuckets.count) / Double(barCount)
        for i in 0..<barCount {
            let start = Int(Double(i) * step)
            let end = max(start + 1, min(allBuckets.count, Int(Double(i + 1) * step)))
            var peak: Float = 0
            for j in start..<end where allBuckets[j] > peak {
                peak = allBuckets[j]
            }
            bars.append(CGFloat(peak))
        }

        let maxPeak = bars.max() ?? 1
        let norm = maxPeak > 0.02 ? maxPeak : 1
        return bars.map { val in
            let scaled = pow(Double(val / norm), 0.72)
            return CGFloat(min(1.0, max(0.08, scaled)))
        }
    }

    private nonisolated static func fallbackWaveform(for id: UUID, barCount: Int) -> [CGFloat] {
        var bytes: [UInt8] = []
        withUnsafeBytes(of: id.uuid) { bytes.append(contentsOf: $0) }
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for (idx, b) in bytes.enumerated() {
            state ^= UInt64(b) &<< ((idx % 8) * 8)
            state &*= 0xBF58_476D_1CE4_E5B9
        }
        var bars: [CGFloat] = []
        bars.reserveCapacity(barCount)
        for i in 0..<barCount {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let rand = Double((state >> 33) & 0xFFFF) / 65535.0
            let phase = Double(i) / Double(max(1, barCount - 1))
            let syllable = 0.5 + 0.5 * sin(phase * .pi * 5.0 + rand * 1.4)
            let height = (phase < 0.08 || phase > 0.92) ? 0.14 : (0.14 + 0.78 * rand * syllable)
            bars.append(CGFloat(min(1.0, max(0.10, height))))
        }
        return bars
    }
}

// MARK: - Pure-Swift Ogg/Opus -> Apple Core Audio Format (.caf) Remuxer

private enum OggOpusToCAFRemuxer {
    static func remux(oggData: Data) -> Data? {
        let bytes = [UInt8](oggData)
        var offset = 0
        var channels: UInt32 = 1
        var preSkip: Int32 = 312
        var parsedHead = false
        var parsedTags = false

        var packets: [(bytes: [UInt8], frames: UInt64)] = []
        var pendingPacket: [UInt8] = []

        while offset + 27 <= bytes.count {
            guard bytes[offset] == 0x4F, // 'O'
                  bytes[offset + 1] == 0x67, // 'g'
                  bytes[offset + 2] == 0x67, // 'g'
                  bytes[offset + 3] == 0x53  // 'S'
            else {
                break
            }

            let segmentCount = Int(bytes[offset + 26])
            let tableStart = offset + 27
            let dataStart = tableStart + segmentCount
            guard dataStart <= bytes.count else { break }

            var payloadOffset = dataStart
            for segIdx in 0..<segmentCount {
                let segLen = Int(bytes[tableStart + segIdx])
                guard payloadOffset + segLen <= bytes.count else { break }
                if segLen > 0 {
                    pendingPacket.append(contentsOf: bytes[payloadOffset..<(payloadOffset + segLen)])
                }
                payloadOffset += segLen

                if segLen < 255 {
                    if !pendingPacket.isEmpty {
                        if !parsedHead,
                           pendingPacket.count >= 19,
                           Data(pendingPacket.prefix(8)) == Data("OpusHead".utf8)
                        {
                            channels = UInt32(max(1, pendingPacket[9]))
                            preSkip = Int32(UInt16(pendingPacket[10]) | (UInt16(pendingPacket[11]) << 8))
                            parsedHead = true
                        } else if !parsedTags,
                                  pendingPacket.count >= 8,
                                  Data(pendingPacket.prefix(8)) == Data("OpusTags".utf8)
                        {
                            parsedTags = true
                        } else if parsedHead {
                            let frameCount = opusPacketFrameCount48k(pendingPacket)
                            packets.append((bytes: pendingPacket, frames: frameCount))
                        }
                    }
                    pendingPacket.removeAll(keepingCapacity: true)
                }
            }
            offset = payloadOffset
        }

        guard parsedHead, !packets.isEmpty else { return nil }

        let uniformFrames = packets.allSatisfy { $0.frames == packets[0].frames } ? UInt32(packets[0].frames) : 0
        let totalFrames = packets.reduce(UInt64(0)) { $0 + $1.frames }
        let validFrames = Int64(max(0, Int64(totalFrames) - Int64(preSkip)))

        var out = Data()
        // CAF file header: 'caff', version=1, flags=0
        out.append(contentsOf: [0x63, 0x61, 0x66, 0x66])
        appendUInt16BE(&out, 1)
        appendUInt16BE(&out, 0)

        // 'desc' chunk (32 bytes)
        out.append(contentsOf: [0x64, 0x65, 0x73, 0x63])
        appendInt64BE(&out, 32)
        appendUInt64BE(&out, Double(48_000).bitPattern)
        out.append(contentsOf: [0x6F, 0x70, 0x75, 0x73]) // 'opus'
        appendUInt32BE(&out, 0) // formatFlags
        appendUInt32BE(&out, 0) // bytesPerPacket (variable)
        appendUInt32BE(&out, uniformFrames) // framesPerPacket (constant or 0 when variable)
        appendUInt32BE(&out, channels)
        appendUInt32BE(&out, 0) // bitsPerChannel

        // 'pakt' chunk
        var packetEntries = Data()
        for pkt in packets {
            appendVarint(&packetEntries, UInt64(pkt.bytes.count))
            if uniformFrames == 0 {
                appendVarint(&packetEntries, pkt.frames)
            }
        }
        out.append(contentsOf: [0x70, 0x61, 0x6B, 0x74])
        appendInt64BE(&out, Int64(24 + packetEntries.count))
        appendInt64BE(&out, Int64(packets.count))
        appendInt64BE(&out, validFrames)
        appendInt32BE(&out, preSkip)
        appendInt32BE(&out, 0) // remainderFrames
        out.append(packetEntries)

        // 'data' chunk: 4-byte editCount (0) + packet bytes
        let audioByteCount = packets.reduce(0) { $0 + $1.bytes.count }
        out.append(contentsOf: [0x64, 0x61, 0x74, 0x61])
        appendInt64BE(&out, Int64(4 + audioByteCount))
        appendUInt32BE(&out, 0) // editCount
        for pkt in packets {
            out.append(contentsOf: pkt.bytes)
        }

        return out
    }

    /// Computes total 48 kHz samples encoded in an Opus packet from its TOC header (RFC 6716 Section 3.1/3.2).
    private static func opusPacketFrameCount48k(_ packet: [UInt8]) -> UInt64 {
        guard let toc = packet.first else { return 960 }
        let config = Int((toc >> 3) & 0x1F)
        let code = Int(toc & 0x03)

        let frameSamples: UInt64
        switch config {
        case 0, 4, 8: frameSamples = 480
        case 1, 5, 9: frameSamples = 960
        case 2, 6, 10: frameSamples = 1920
        case 3, 7, 11: frameSamples = 2880
        case 12, 14: frameSamples = 480
        case 13, 15: frameSamples = 960
        case 16, 20, 24, 28: frameSamples = 120
        case 17, 21, 25, 29: frameSamples = 240
        case 18, 22, 26, 30: frameSamples = 480
        case 19, 23, 27, 31: frameSamples = 960
        default: frameSamples = 960
        }

        let framesInPacket: UInt64
        switch code {
        case 0:
            framesInPacket = 1
        case 1, 2:
            framesInPacket = 2
        default:
            framesInPacket = packet.count > 1 ? UInt64(max(1, Int(packet[1] & 0x3F))) : 1
        }
        return min(5760, max(120, frameSamples * framesInPacket))
    }

    private static func appendVarint(_ data: inout Data, _ value: UInt64) {
        var v = value
        var encoded: [UInt8] = [UInt8(v & 0x7F)]
        v >>= 7
        while v > 0 {
            encoded.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        for b in encoded.reversed() {
            data.append(b)
        }
    }

    private static func appendUInt16BE(_ data: inout Data, _ val: UInt16) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32BE(_ data: inout Data, _ val: UInt32) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendInt32BE(_ data: inout Data, _ val: Int32) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64BE(_ data: inout Data, _ val: UInt64) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendInt64BE(_ data: inout Data, _ val: Int64) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
}
