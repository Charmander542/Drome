import Foundation

struct DailyMix: Codable, Identifiable, Hashable {
    var id: String
    var index: Int
    var title: String
    var subtitle: String
    var colors: [String]
    var coverArtIds: [String]
    var songs: [Song]
    /// Short headline for the cover art when `title` is a sentence. Optional so
    /// shelves cached before it existed still decode.
    var coverTitle: String? = nil

    /// Fingerprint of the pack contents — art / Home rail must refresh when this changes,
    /// even if the mix id and lead artists stay the same.
    var contentSignature: String {
        let songPart = songs.prefix(12).map(\.id).joined(separator: ",")
        let coverPart = coverArtIds.prefix(4).joined(separator: ",")
        return "\(songPart)|\(coverPart)"
    }
}
