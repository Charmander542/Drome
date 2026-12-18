import SwiftUI

#if os(iOS) || os(macOS)
/// A cover rising a little under the pointer, on the Mac and on an iPad with
/// a trackpad or mouse: a slight spring up and a deeper shadow. Under Reduce
/// Motion only the shadow changes. After Aura's `MacHoverLift`
/// (adrbn/aura, GPL-3.0).
private struct HoverLift: ViewModifier {
    var scale: CGFloat
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(hovering && !reduceMotion ? scale : 1)
            .shadow(color: .black.opacity(hovering ? 0.35 : 0),
                    radius: hovering ? 14 : 0, y: hovering ? 8 : 0)
            .animation(.spring(duration: 0.3, bounce: 0.25), value: hovering)
            .onHover { hovering = $0 }
    }
}

extension View {
    func hoverLift(scale: CGFloat = 1.035) -> some View {
        modifier(HoverLift(scale: scale))
    }
}
#endif
