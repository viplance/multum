import Foundation
import Testing
@testable import MultumCore

@Suite("Shared location attachments")
struct MessageLocationTests {
    @Test func geoJSONAndMapsLink() throws {
        let attachment = MessageAttachment(filename: "Location.geojson", mimeType: "application/geo+json", remotePayload: #"{"type":"Feature","geometry":{"type":"Point","coordinates":[29.1,36.6]},"properties":{"name":"A & B","address":"Street"}}"#)
        let location = try #require(MessageLocation(attachment: attachment))
        #expect(location.latitude == 36.6)
        #expect(location.longitude == 29.1)
        let url = try #require(URLComponents(url: location.appleMapsURL, resolvingAgainstBaseURL: false))
        #expect(url.host == "maps.apple.com")
        #expect(url.queryItems?.first(where: { $0.name == "q" })?.value == "A & B")
        #expect(url.queryItems?.first(where: { $0.name == "ll" })?.value == "36.6,29.1")
        let decoded = try JSONDecoder().decode(MessageAttachment.self, from: JSONEncoder().encode(attachment))
        #expect(MessageLocation(attachment: decoded) == location)
    }
    @Test func invalidCoordinates() {
        for coordinates in ["[0,91]", "[181,0]", "[]", "[1]", "[1,2,3]"] {
            let attachment = MessageAttachment(filename: "Location.geojson", mimeType: "application/geo+json", remotePayload: "{\"type\":\"Feature\",\"geometry\":{\"type\":\"Point\",\"coordinates\":\(coordinates)}}")
            #expect(MessageLocation(attachment: attachment) == nil)
        }
    }
}
