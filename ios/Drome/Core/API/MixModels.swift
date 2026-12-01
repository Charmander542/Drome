import Foundation

struct DailyMix: Codable, Identifiable, Hashable {
    var id: String
    var index: Int
    var title: String
    var subtitle: String
    var colors: [String]
    var coverArtIds: [String]
    var songs: [Song]
}
