import SwiftUI

extension View {
    /// A Mac sheet is only as big as its content asks to be, and the phone's
    /// lists and pages ask for very little, so on the Mac this gives a sheet
    /// a window-like size. iPhone and iPad sheets keep sizing themselves.
    @ViewBuilder
    func macSheetSize(width: CGFloat = 520, height: CGFloat = 620) -> some View {
        #if os(macOS)
        frame(minWidth: width, idealWidth: width, maxWidth: .infinity,
              minHeight: height, idealHeight: height, maxHeight: .infinity)
        #else
        self
        #endif
    }
}
