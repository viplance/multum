import Foundation

/// A provider-independent GeoJSON Point attachment. GeoJSON stores longitude first.
public struct MessageLocation: Hashable, Sendable {
    public let latitude: Double
    public let longitude: Double
    public let name: String
    public let address: String

    private struct Feature: Decodable {
        struct Geometry: Decodable { let type: String; let coordinates: [Double] }
        struct Properties: Decodable { let name: String?; let address: String? }
        let type: String
        let geometry: Geometry
        let properties: Properties?
    }

    public init?(attachment: MessageAttachment) {
        guard attachment.mimeType == "application/geo+json", let payload = attachment.remotePayload,
              let data = payload.data(using: .utf8), let feature = try? JSONDecoder().decode(Feature.self, from: data),
              feature.type == "Feature", feature.geometry.type == "Point", feature.geometry.coordinates.count == 2 else { return nil }
        let longitude = feature.geometry.coordinates[0], latitude = feature.geometry.coordinates[1]
        guard latitude.isFinite, longitude.isFinite, (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        self.latitude = latitude; self.longitude = longitude
        name = feature.properties?.name ?? ""
        address = feature.properties?.address ?? ""
    }

    public var appleMapsURL: URL {
        var url = URLComponents()
        url.scheme = "https"; url.host = "maps.apple.com"; url.path = "/"
        url.queryItems = [URLQueryItem(name: "ll", value: "\(latitude),\(longitude)"),
                          URLQueryItem(name: "q", value: name.isEmpty ? "\(latitude),\(longitude)" : name)]
        return url.url!
    }
}
