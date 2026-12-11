// Wire format for the existing bridge output endpoint.
import Foundation

struct TeamOutputActivity: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var threadID: String?
    var text: String
    var at: Date
    var live: Bool
    var bytesReceived: Int? = nil
}

