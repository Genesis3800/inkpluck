import SwiftUI

struct FragmentReview: View {
    let model: PanelModel
    let sourceScale: CGFloat
    let maxHeight: CGFloat
    let editing: FocusState<PanelInput?>.Binding
    @State private var cardsHeight: CGFloat = 157

    var body: some View {
        let fragments = model.fragments
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Selections (\(fragments.count))").font(.headline).foregroundStyle(.primary)
                Spacer()
                if fragments.isEmpty {
                    Button("Undo", action: model.undoClearFragments)
                        .keyboardShortcut(editing.wrappedValue == nil ? KeyboardShortcut("z", modifiers: .command) : nil)
                        .accessibilityIdentifier("undoClearFragments")
                        .help("Restore the cleared selections and their edits")
                } else {
                    Button("Clear All") {
                        editing.wrappedValue = nil
                        model.clearAllFragments()
                    }
                    .accessibilityIdentifier("clearAllFragments")
                    .help("Clear all selections on this image")
                }
            }
            .buttonStyle(.borderless)
            if !fragments.isEmpty {
                let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: min(2, fragments.count))
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 8) {
                            ForEach(fragments.enumerated(), id: \.element.id) { index, fragment in
                                // A field can resign focus before SwiftUI redraws the card with its last edit.
                                let text = Binding(
                                    get: { model.fragments.first { $0.id == fragment.id }?.text ?? fragment.text },
                                    set: { model.editFragment(fragment.id, text: $0) }
                                )
                                FragmentCard(fragment: fragment, number: index + 1, sourceScale: sourceScale,
                                             editing: editing, text: text,
                                             remove: { model.removeFragment(fragment.id) })
                            }
                        }
                        .padding(2)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardsHeight = $0 }
                    }
                    .onChange(of: fragments.count) { before, after in
                        if after > max(before, 2), let id = fragments.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(maxHeight, cardsHeight))
            }
        }
    }
}

private struct FragmentCard: View {
    let fragment: SelectedFragment
    let number: Int
    let sourceScale: CGFloat
    let editing: FocusState<PanelInput?>.Binding
    let text: Binding<String>
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(number, format: .number)
                    .font(.caption2.monospacedDigit().bold())
                    .foregroundStyle(.white)
                    .frame(minWidth: 17, minHeight: 17)
                    .background(Color.accentColor, in: Capsule())
                    .accessibilityLabel("Selection \(number)")
                if fragment.span.boxes.count < 2 {
                    Text("Line \(fragment.span.firstLine)")
                } else {
                    Text("Lines \(fragment.span.firstLine)–\(fragment.span.firstLine + fragment.span.boxes.count - 1)")
                }
                Spacer(minLength: 0)
                Button(action: remove) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 20, minHeight: 20)
                    .accessibilityLabel("Remove selection \(number)")
                    .help("Remove selection \(number)")
            }
            .font(.caption)
            MagnifiedSource(fragment: fragment, sourceScale: sourceScale)
                .accessibilityLabel("Source for selection \(number), \(fragment.span.text)")
            Text("Text to copy").font(.caption2)
            TextField("Text to copy", text: text, axis: .vertical)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.primary)
                .autocorrectionDisabled()
                .lineLimit(1...2)
                .textFieldStyle(.roundedBorder)
                .focused(editing, equals: .fragment(fragment.id))
                .accessibilityLabel("Text to copy for selection \(number)")
        }
        .padding(8)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator).allowsHitTesting(false) }
    }
}

private struct MagnifiedSource: View {
    let fragment: SelectedFragment
    let sourceScale: CGFloat

    var body: some View {
        GeometryReader { viewport in
            let cropRect = fragment.cropRect
            let lineHeight = max(1, fragment.span.boxes.first?.height ?? cropRect.height)
            // Scale from the displayed screenshot. Tiny source type also gets a legible minimum.
            let target = max(2 * sourceScale, 26 / lineHeight)
            let fit = min(viewport.size.width / cropRect.width, viewport.size.height / cropRect.height)
            let minimumLegible = min(target, max(1.5 * sourceScale, 20 / lineHeight))
            let scale = fit >= minimumLegible ? min(fit, target) : min(target, viewport.size.height / (lineHeight * 1.5))
            let width = cropRect.width * scale, height = cropRect.height * scale
            ScrollView([.horizontal, .vertical]) {
                Image(decorative: fragment.crop, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: width, height: height)
                    .overlay {
                        Canvas { context, _ in
                            for box in fragment.span.boxes {
                                let rect = CGRect(x: (box.minX - cropRect.minX) * scale,
                                                  y: (box.minY - cropRect.minY) * scale,
                                                  width: box.width * scale, height: box.height * scale)
                                let outline = Path(roundedRect: rect, cornerRadius: 2)
                                context.fill(outline, with: .color(.accentColor.opacity(0.14)))
                                context.stroke(outline, with: .color(.accentColor.opacity(0.72)), lineWidth: 1)
                            }
                        }
                    }
                    .frame(minWidth: viewport.size.width, minHeight: viewport.size.height)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(height: 66)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
    }
}
