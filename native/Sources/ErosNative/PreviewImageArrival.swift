import SwiftUI
import UIKit
import ErosServices

struct PreviewImageArrival<Key: Hashable, Content: View>: View {
    let key: Key
    let ready: Bool
    let memory: PreviewRenderMemory<Key, UIImage>
    @ViewBuilder let content: (Double) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.galleryCoverSlot) private var coverSlot
    @State private var visibleInScrollView = false
    private var visible: Bool { coverSlot?.visible ?? visibleInScrollView }
    @State private var state = PreviewArrivalState<Key>()

    private struct Presentation: Equatable {
        let key: Key
        let ready: Bool
        let visible: Bool
    }

    var body: some View {
        let tracksGeometry = coverSlot == nil
        let waits = !reduceMotion && visible && state.waitsForImage(key) && !memory.hasPresented(key)
        content(waits ? 0 : 1)
            .onGeometryChange(for: Bool.self) { tracksGeometry && $0.isInPreviewViewport() } action: { if coverSlot == nil { visibleInScrollView = $0 } }
            .onChange(of: Presentation(key: key, ready: ready, visible: visible), initial: true) { _, next in
                let animate = next.ready && next.visible && waits
                var updated = state
                updated.observe(key: next.key, visible: next.visible, ready: next.ready)
                if next.ready && next.visible { memory.recordPresentation(next.key) }
                if animate {
                    withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.16)) { state = updated }
                } else {
                    state = updated
                }
            }
            .onDisappear {
                visibleInScrollView = false
                state = PreviewArrivalState()
            }
    }
}

extension GeometryProxy {
    func isInPreviewViewport(margin: CGFloat = 0) -> Bool {
        let local = CGRect(origin:.zero, size:size)
        guard !local.isEmpty else { return false }
        guard let viewport = bounds(of:.scrollView) ?? bounds(of:.named("ehako.window")) else { return true }
        return local.intersects(viewport.insetBy(dx:0, dy:-margin))
    }
}

extension View {
    func previewImageOpacity(_ opacity: Double) -> some View {
        self.opacity(opacity)
            .background {
                // The source still contains a visible surface when the fade begins.
                Color(uiColor: .secondarySystemGroupedBackground).opacity(1 - opacity)
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}
