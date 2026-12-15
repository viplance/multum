import Foundation
import zlib

public enum TGSStickerDecoderError: Error, LocalizedError, Sendable, Equatable {
    case emptyData
    case invalidGzipData
    case decompressionFailed(Int32)
    case outputTooLarge

    public var errorDescription: String? {
        switch self {
        case .emptyData:
            return "Animated sticker data is empty."
        case .invalidGzipData:
            return "Animated sticker data is not valid gzip."
        case .decompressionFailed(let code):
            return "Failed to decompress animated sticker (zlib error \(code))."
        case .outputTooLarge:
            return "Decompressed animated sticker exceeds size limit."
        }
    }
}

public enum TGSStickerDecoder: Sendable {
    public static let maxDecompressedBytes = 10 * 1024 * 1024

    public static func isAnimatedSticker(filename: String, mimeType: String) -> Bool {
        if mimeType.lowercased() == "application/x-tgsticker" {
            return true
        }
        return (filename as NSString).pathExtension.lowercased() == "tgs"
    }

    public static func attachmentPreviewLabel(filename: String, mimeType: String) -> String {
        if isAnimatedSticker(filename: filename, mimeType: mimeType) {
            return "Sticker"
        }
        return "📎 \(filename)"
    }

    public static func humanReadablePreview(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return raw }

        let prefix: String
        let body: String
        if let range = trimmed.range(of: ": ") {
            prefix = String(trimmed[..<range.upperBound])
            body = String(trimmed[range.upperBound...])
        } else {
            prefix = ""
            body = trimmed
        }

        var normalized = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("📎") {
            normalized = String(normalized.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if normalized.hasPrefix("["), normalized.hasSuffix("]"), normalized.count >= 2 {
            normalized = String(normalized.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let lower = normalized.lowercased()
        if lower.hasSuffix(".tgs") || lower == "sticker" {
            return prefix + "Sticker"
        }
        return raw
    }

    public static func decompress(at url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        return try decompress(data)
    }

    public static func decompress(_ data: Data) throws -> Data {
        guard !data.isEmpty else {
            throw TGSStickerDecoderError.emptyData
        }

        if data.first == UInt8(ascii: "{") {
            return data
        }

        guard data.count >= 2, data[data.startIndex] == 0x1F, data[data.startIndex + 1] == 0x8B else {
            throw TGSStickerDecoderError.invalidGzipData
        }

        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            15 + 32,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw TGSStickerDecoderError.decompressionFailed(initStatus)
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let result: Int32 = data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: Bytef.self).baseAddress else {
                return Z_DATA_ERROR
            }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: baseAddress)
            stream.avail_in = uInt(data.count)

            while true {
                let status: Int32 = buffer.withUnsafeMutableBytes { outRaw in
                    guard let outBase = outRaw.bindMemory(to: Bytef.self).baseAddress else {
                        return Z_BUF_ERROR
                    }
                    stream.next_out = outBase
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }

                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if output.count + produced > maxDecompressedBytes {
                        return Z_MEM_ERROR
                    }
                    output.append(buffer, count: produced)
                }

                if status == Z_STREAM_END {
                    return Z_STREAM_END
                }
                if status != Z_OK {
                    return status
                }
            }
        }

        if result == Z_MEM_ERROR {
            throw TGSStickerDecoderError.outputTooLarge
        }
        guard result == Z_STREAM_END else {
            throw TGSStickerDecoderError.decompressionFailed(result)
        }
        return output
    }
}
