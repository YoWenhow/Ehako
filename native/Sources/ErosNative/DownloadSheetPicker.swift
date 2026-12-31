import SwiftUI
import UIKit

@MainActor @Observable final class DownloadPickerPresentation {
    var opened: UUID?
}


/// Keep the collapsed value secondary and draw the expanded choices with system primary text.
struct DownloadSheetPicker<Value: Hashable>: View {
    struct Option: Identifiable {
        let id: Value
        let title: String
        let symbol: String
    }

    let title: LocalizedStringKey
    let selection: Value
    let options: [Option]
    let select: (Value) -> Void
    @Environment(DownloadPickerPresentation.self) private var presentation
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var id = UUID()
    @State private var availableWidth: CGFloat = 0
    @State private var inline = false
    @AccessibilityFocusState private var focused: Bool
    private var expanded: Bool { presentation.opened == id }
    private var menuWidth: CGFloat { min(320, availableWidth) }
    private var needsInline: Bool {
        let font = UIFont.preferredFont(forTextStyle:.body)
        let fixed = 32 + 20 + max(font.lineHeight, 22) * 2
        return typeSize.isAccessibilitySize || options.contains {
            ($0.title as NSString).size(withAttributes:[.font:font]).width + fixed > menuWidth
        }
    }
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let current = options.first { $0.id == selection }
        Button {
            if expanded { presentation.opened = nil }
            else {
                inline = needsInline
                presentation.opened = id
            }
        } label: {
            LabeledContent {
                HStack(spacing: 5) {
                    Text(verbatim: current?.title ?? "").lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.medium))
                }
                .foregroundStyle(.secondary)
                .popover(isPresented: Binding(get: { expanded && !inline }, set: {
                    if !$0 && expanded && !inline { presentation.opened = nil }
                })) {
                    ViewThatFits(in: .vertical) {
                        rows.fixedSize(horizontal: false, vertical: true)
                        ScrollView { rows }
                    }
                    .frame(width: menuWidth)
                    .presentationCompactAdaptation(.popover)
                }
            } label: {
                Text(title)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityFocused($focused)
        .onGeometryChange(for:CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: current?.title ?? ""))
        .onChange(of: isEnabled) { _, enabled in
            if !enabled && expanded { presentation.opened = nil }
        }
        .onChange(of:typeSize) { if expanded { presentation.opened = nil } }
        .onChange(of:availableWidth) { if expanded { presentation.opened = nil } }
        if expanded && inline { rows }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(options) { item in
                Button {
                    presentation.opened = nil
                    focused = true
                    if isEnabled { select(item.id) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark").fontWeight(.semibold)
                            .opacity(item.id == selection ? 1 : 0).accessibilityHidden(true)
                        Image(systemName: item.symbol).frame(minWidth: 22).accessibilityHidden(true)
                        Text(verbatim: item.title).multilineTextAlignment(.leading).fixedSize(horizontal:false, vertical:true)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item.id == selection ? .isSelected : [])
            }
        }
        .padding(.vertical, 6)
    }
}
