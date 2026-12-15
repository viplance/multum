import Foundation
import Testing
import zlib
@testable import MultumCore

@Suite("TGSStickerDecoder")
struct TGSStickerDecoderTests {
    private static func gzipCompress(_ input: Data) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            15 + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        #expect(initStatus == Z_OK)
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = 16 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let finishStatus: Int32 = input.withUnsafeBytes { rawBuffer in
            let base = rawBuffer.bindMemory(to: Bytef.self).baseAddress
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base)
            stream.avail_in = uInt(input.count)

            while true {
                let status: Int32 = buffer.withUnsafeMutableBytes { outRaw in
                    let outBase = outRaw.bindMemory(to: Bytef.self).baseAddress
                    stream.next_out = outBase
                    stream.avail_out = uInt(chunkSize)
                    return deflate(&stream, Z_FINISH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    output.append(buffer, count: produced)
                }
                if status == Z_STREAM_END || status != Z_OK {
                    return status
                }
            }
        }
        #expect(finishStatus == Z_STREAM_END)
        return output
    }

    @Test("Round-trips gzip-compressed Lottie JSON")
    func roundTripGzipLottieJSON() throws {
        let json = #"{"v":"5.5.2","fr":60,"ip":0,"op":60,"w":512,"h":512,"nm":"TestSticker","ddd":0,"assets":[],"layers":[]}"#
        let raw = Data(json.utf8)
        let compressed = try Self.gzipCompress(raw)

        #expect(compressed.count >= 2)
        #expect(compressed[0] == 0x1F && compressed[1] == 0x8B)

        let decompressed = try TGSStickerDecoder.decompress(compressed)
        #expect(decompressed == raw)
        #expect(String(data: decompressed, encoding: .utf8) == json)
    }

    @Test("Passes through plain Lottie JSON unchanged")
    func plainJsonPassthrough() throws {
        let json = #"{"v":"5.7.0","layers":[]}"#
        let raw = Data(json.utf8)
        let result = try TGSStickerDecoder.decompress(raw)
        #expect(result == raw)
    }

    @Test("Throws on empty and invalid gzip data")
    func rejectsEmptyAndCorruptData() {
        #expect(throws: TGSStickerDecoderError.emptyData) {
            _ = try TGSStickerDecoder.decompress(Data())
        }

        #expect(throws: TGSStickerDecoderError.invalidGzipData) {
            _ = try TGSStickerDecoder.decompress(Data([0x00, 0x01, 0x02, 0x03]))
        }

        let corruptGzip = Data([0x1F, 0x8B, 0x08, 0x00, 0xFF, 0xFF, 0xFF])
        #expect(throws: TGSStickerDecoderError.self) {
            _ = try TGSStickerDecoder.decompress(corruptGzip)
        }
    }

    @Test("Identifies .tgs and application/x-tgsticker attachments")
    func identifiesAnimatedStickers() {
        #expect(TGSStickerDecoder.isAnimatedSticker(filename: "AnimatedSticker.tgs", mimeType: "application/x-tgsticker"))
        #expect(TGSStickerDecoder.isAnimatedSticker(filename: "sticker.TGS", mimeType: "application/octet-stream"))
        #expect(TGSStickerDecoder.isAnimatedSticker(filename: "sticker.bin", mimeType: "application/x-tgsticker"))
        #expect(!TGSStickerDecoder.isAnimatedSticker(filename: "sticker.webp", mimeType: "image/webp"))
    }

    @Test("Formats human-readable sticker previews")
    func formatsHumanReadablePreviews() {
        #expect(TGSStickerDecoder.attachmentPreviewLabel(filename: "AnimatedSticker.tgs", mimeType: "application/x-tgsticker") == "Sticker")
        #expect(TGSStickerDecoder.attachmentPreviewLabel(filename: "photo.jpg", mimeType: "image/jpeg") == "📎 photo.jpg")

        #expect(TGSStickerDecoder.humanReadablePreview("AnimatedSticker.tgs") == "Sticker")
        #expect(TGSStickerDecoder.humanReadablePreview("📎 AnimatedSticker.tgs") == "Sticker")
        #expect(TGSStickerDecoder.humanReadablePreview("[AnimatedSticker.tgs]") == "Sticker")
        #expect(TGSStickerDecoder.humanReadablePreview("[sticker]") == "Sticker")
        #expect(TGSStickerDecoder.humanReadablePreview("Alice: 📎 AnimatedSticker.tgs") == "Alice: Sticker")
        #expect(TGSStickerDecoder.humanReadablePreview("You: AnimatedSticker.tgs") == "You: Sticker")
        #expect(TGSStickerDecoder.humanReadablePreview("Hello world") == "Hello world")
    }
}
