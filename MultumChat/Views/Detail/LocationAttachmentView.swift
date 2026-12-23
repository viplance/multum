import SwiftUI
import MapKit
import MultumCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct LocationAttachmentView: View {
    let location: MessageLocation
    let isOutgoing: Bool
    let thumbnailPath: String?
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @State private var snapshot: MKMapSnapshotter.Snapshot?
    @State private var snapshotFailed = false

    private static let snapshots: NSCache<NSString, MKMapSnapshotter.Snapshot> = {
        let cache = NSCache<NSString, MKMapSnapshotter.Snapshot>()
        cache.countLimit = 24
        return cache
    }()

    private var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude)
    }

    private var thumbnail: Image? {
        thumbnailPath.flatMap { AttachmentBubbleCard.loadPlatformImage(path: $0) }
    }

    private var snapshotImage: Image? {
        guard let snapshot else { return nil }
        #if os(macOS)
        return Image(nsImage: snapshot.image)
        #else
        return Image(uiImage: snapshot.image)
        #endif
    }

    private var cacheKey: String { "\(location.latitude),\(location.longitude),\(colorScheme)" }

    private func openMapItem() -> Bool {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        item.name = location.name.isEmpty ? L("Location") : location.name
        return item.openInMaps()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if !openMapItem() { openURL(location.appleMapsURL) }
            } label: {
                ZStack {
                    if let thumbnail {
                        thumbnail.resizable().scaledToFill()
                    } else if let image = snapshotImage, let snapshot {
                        image.resizable().scaledToFill()
                        let point = snapshot.point(for: coordinate)
                        Image(systemName: "mappin.circle.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .red)
                            .font(.system(size: 28))
                            .position(x: point.x, y: point.y - 14)
                    } else {
                        Color.secondary.opacity(0.12)
                        if snapshotFailed {
                            Label(L("Map preview unavailable"), systemImage: "mappin.and.ellipse")
                                .font(.caption)
                        } else {
                            MultumSpinnerView(height: 18)
                        }
                    }
                }
                .frame(width: 280, height: 160)
                .clipped()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .bottomLeading) {
                if thumbnail == nil, snapshot != nil {
                    Label("Maps", systemImage: "apple.logo")
                        .font(.caption.weight(.semibold))
                        .padding(4)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 4))
                        .padding(5)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if thumbnail == nil, snapshot != nil {
                    Link("Legal", destination: URL(string: "https://www.apple.com/legal/internet-services/maps/")!)
                        .font(.caption2)
                        .padding(4)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 4))
                        .padding(5)
                }
            }
            .accessibilityLabel(L("Location map preview") + ". " + L("Open in Apple Maps"))
            .accessibilityIdentifier("chat-location-map-preview")
            if !location.name.isEmpty { Text(location.name).font(.subheadline.weight(.semibold)) }
            if !location.address.isEmpty { Text(location.address).font(.caption).fixedSize(horizontal: false, vertical: true) }
            Link(destination: location.appleMapsURL) {
                Label(L("Open in Apple Maps"), systemImage: "map")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chat-location-open-apple-maps")
            .environment(\.openURL, OpenURLAction { _ in
                openMapItem() ? .handled : .systemAction
            })
        }
        .frame(width: 280, alignment: .leading)
        .foregroundStyle(isOutgoing ? Color.white : Color.primary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-location-card")
        .task(id: cacheKey + (thumbnailPath ?? "")) { await loadSnapshot() }
    }

    @MainActor private func loadSnapshot() async {
        snapshot = nil
        snapshotFailed = false
        guard thumbnail == nil else { return }
        if let cached = Self.snapshots.object(forKey: cacheKey as NSString) { snapshot = cached; return }
        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(center: coordinate, latitudinalMeters: 800, longitudinalMeters: 800)
        options.size = CGSize(width: 280, height: 160)
        #if os(macOS)
        options.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        #else
        options.traitCollection = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
        #endif
        let snapshotter = MKMapSnapshotter(options: options)
        do {
            let image = try await withTaskCancellationHandler {
                try await snapshotter.start()
            } onCancel: {
                snapshotter.cancel()
            }
            guard !Task.isCancelled else { return }
            Self.snapshots.setObject(image, forKey: cacheKey as NSString)
            snapshot = image
        } catch {
            if !Task.isCancelled { snapshotFailed = true }
        }
    }
}
