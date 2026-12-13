import SwiftUI
import PDFKit
import MultumCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct AttachmentPreviewItem: Identifiable {
    let id: UUID
    let attachment: MessageAttachment
    let fileURL: URL
}

#if os(macOS)
@MainActor
final class PDFThumbnailRenderer {
    static let shared = PDFThumbnailRenderer()
    private let cache = NSCache<NSString, NSImage>()

    func thumbnail(for url: URL, targetSize: CGSize = CGSize(width: 480, height: 320)) -> Image? {
        let key = url.path as NSString
        if let cached = cache.object(forKey: key) {
            return Image(nsImage: cached)
        }
        guard let doc = PDFDocument(url: url),
              let page = doc.page(at: 0) else {
            return nil
        }
        let thumb = page.thumbnail(of: targetSize, for: .mediaBox)
        cache.setObject(thumb, forKey: key)
        return Image(nsImage: thumb)
    }
}

@MainActor
func saveAttachmentToDisk(attachment: MessageAttachment, sourceURL: URL) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = attachment.filename
    panel.canCreateDirectories = true
    if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
        panel.directoryURL = downloads
    }
    if panel.runModal() == .OK, let destination = panel.url {
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: sourceURL, to: destination)
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }
}

private struct PDFKitRepresentedView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.document = PDFDocument(url: url)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
        }
    }
}
#else
@MainActor
final class PDFThumbnailRenderer {
    static let shared = PDFThumbnailRenderer()
    private let cache = NSCache<NSString, UIImage>()

    func thumbnail(for url: URL, targetSize: CGSize = CGSize(width: 480, height: 320)) -> Image? {
        let key = url.path as NSString
        if let cached = cache.object(forKey: key) {
            return Image(uiImage: cached)
        }
        guard let doc = PDFDocument(url: url),
              let page = doc.page(at: 0) else {
            return nil
        }
        let thumb = page.thumbnail(of: targetSize, for: .mediaBox)
        cache.setObject(thumb, forKey: key)
        return Image(uiImage: thumb)
    }
}

private struct PDFKitRepresentedView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.document = PDFDocument(url: url)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
        }
    }
}
#endif

struct AttachmentPreviewSheet: View {
    let item: AttachmentPreviewItem
    @Environment(\.dismiss) private var dismiss

    private var isImage: Bool {
        if item.attachment.mimeType.hasPrefix("image/") { return true }
        let ext = item.fileURL.pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "webp", "heic", "gif"].contains(ext)
    }

    private var isPDF: Bool {
        item.attachment.mimeType.localizedCaseInsensitiveContains("pdf")
            || item.fileURL.pathExtension.lowercased() == "pdf"
    }

    private var formattedSize: String {
        if item.attachment.byteSize > 0 {
            return ByteCountFormatter.string(fromByteCount: item.attachment.byteSize, countStyle: .file)
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: item.fileURL.path),
           let size = attrs[.size] as? Int64 {
            return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
        return ""
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            previewBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 540)
        #endif
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.attachment.filename)
                    .font(.headline)
                    .lineLimit(1)
                if !formattedSize.isEmpty {
                    Text(formattedSize)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            #if os(macOS)
            Button {
                saveAttachmentToDisk(attachment: item.attachment, sourceURL: item.fileURL)
            } label: {
                Label("Save As...", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)

            Button {
                NSWorkspace.shared.open(item.fileURL)
            } label: {
                Label("Open", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(.bordered)

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([item.fileURL])
            } label: {
                Label("Finder", systemImage: "folder")
            }
            .buttonStyle(.bordered)
            #else
            ShareLink(item: item.fileURL) {
                Label("Save / Share", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
            #endif

            Button("Close") {
                dismiss()
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    @ViewBuilder
    private var previewBody: some View {
        if isImage, let img = loadPlatformImage(url: item.fileURL) {
            ScrollView([.horizontal, .vertical]) {
                img
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 1100, maxHeight: 820)
                    .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.04))
        } else if isPDF {
            PDFKitRepresentedView(url: item.fileURL)
        } else {
            VStack(spacing: 16) {
                Image(systemName: "doc.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(Color.accentColor)
                Text(item.attachment.filename)
                    .font(.title3.weight(.semibold))
                if !formattedSize.isEmpty {
                    Text(formattedSize)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                #if os(macOS)
                HStack(spacing: 12) {
                    Button {
                        NSWorkspace.shared.open(item.fileURL)
                    } label: {
                        Label("Open in Default App", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        saveAttachmentToDisk(attachment: item.attachment, sourceURL: item.fileURL)
                    } label: {
                        Label("Save As...", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                }
                #else
                ShareLink(item: item.fileURL) {
                    Label("Save or Open in Another App", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                #endif
            }
            .padding(32)
        }
    }

    private func loadPlatformImage(url: URL) -> Image? {
        #if os(macOS)
        guard let nsImage = NSImage(contentsOf: url) else { return nil }
        return Image(nsImage: nsImage)
        #else
        guard let uiImage = UIImage(contentsOfFile: url.path) else { return nil }
        return Image(uiImage: uiImage)
        #endif
    }
}
