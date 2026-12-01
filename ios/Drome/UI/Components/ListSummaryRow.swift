import SwiftUI

/// Closes an album / playlist song list the way a sleeve does — year · count · time
/// at the foot, not floating above the first track. Adapted from Aura `ListSummaryRow`.
struct ListSummaryRow: View {
    let text: String

    /// Plain List’s default minimum row height — keep it so we don’t squash song rows.
    private static let listRowMinimum: CGFloat = 44

    static func text(year: Int? = nil, songCount: Int, seconds: Int?) -> String {
        let length = seconds ?? 0
        return [
            year.map(String.init),
            songCount == 1
                ? String(localized: "1 song")
                : String(localized: "\(songCount) songs"),
            length > 0 ? Formatters.longDuration(seconds: max(length, 60)) : nil,
        ].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(DromeTheme.muted)
            .padding(.top, DromeTheme.Space.rail)
            .frame(maxWidth: .infinity, minHeight: Self.listRowMinimum, alignment: .topLeading)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
            // Inlined: `dromeHideListSeparators` lives in SharedViews.swift, which
            // DromeTV does not compile. Both modifiers exist on iOS 15+ and tvOS 15+;
            // this target’s deployment is 18.
            .listRowSeparator(.hidden)
            .listSectionSeparator(.hidden)
    }
}
