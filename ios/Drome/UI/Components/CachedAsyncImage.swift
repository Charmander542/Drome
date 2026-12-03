import SwiftUI

/// AsyncImage wrapper that uses URLCache for automatic HTTP caching.
/// Avoids repeated downloads during rapid list scrolls without manual caching.
struct CachedAsyncImage<Content: View>: View {
    let url: URL?
    @ViewBuilder let content: (AsyncImagePhase) -> Content

    var body: some View {
        if let url {
            AsyncImage(url: url) { phase in
                content(phase)
            }
        } else {
            content(.empty)
        }
    }
}

#Preview {
    CachedAsyncImage(url: URL(string: "https://via.placeholder.com/150")) { phase in
        switch phase {
        case .success(let image):
            image.resizable().aspectRatio(contentMode: .fill)
        default:
            Color.gray
        }
    }
    .frame(width: 150, height: 150)
}
