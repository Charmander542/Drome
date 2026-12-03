import SwiftUI

/// Reusable clear button for search fields with consistent styling.
struct ClearSearchButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(DromeTheme.muted)
        }
        .accessibilityLabel("Clear search")
    }
}

#Preview {
    ClearSearchButton(action: {})
}
