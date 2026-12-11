import AppKit
import SwiftUI

struct UpdateOffer: Equatable, Identifiable {
    let build: String
    let displayVersion: String
    var id: String { build }
}

@MainActor
protocol UpdateChecking: AnyObject {
    var canCheck: Bool { get }
    var availableUpdate: UpdateOffer? { get }
    var didJustUpdate: Bool { get }
    var automaticChecks: Bool { get }
    func setAutomaticChecks(_ enabled: Bool)
    func check()
    func acknowledgeUpdate()
}

struct InkpluckSettingsView: View {
    let model: PanelModel
    let loginItem: LoginItem
    let navigation: SettingsNavigation
    var updates: (any UpdateChecking)?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                paneButton(.general, title: "General", icon: "gearshape")
                paneButton(.storage, title: "Storage", icon: "archivebox")
            }
            .padding(.vertical, 9)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch navigation.pane {
                    case .general: GeneralSettingsView(model: model, loginItem: loginItem, updates: updates)
                    case .storage: StorageSettingsView(model: model)
                    }
                    if let error = model.settingsError {
                        Text(verbatim: error).font(.callout).foregroundStyle(.red)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            model.startHistory()
            loginItem.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem.refresh()
        }
    }

    private func paneButton(_ pane: SettingsPane, title: LocalizedStringKey, icon: String) -> some View {
        let selected = navigation.pane == pane
        return Button {
            guard navigation.pane != pane else { return }
            model.cancelStorageChange()
            navigation.pane = pane
        } label: {
            Label(title, systemImage: icon)
                .font(.body.weight(.medium))
                .padding(.vertical, 5).padding(.horizontal, 13)
                .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .background(.tint.opacity(selected ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct GeneralSettingsView: View {
    let model: PanelModel
    let loginItem: LoginItem
    let updates: (any UpdateChecking)?

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable().frame(width: 50, height: 50).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Inkpluck").font(.caption).foregroundStyle(.secondary)
                Text("General").font(.title2.bold())
            }
        }
        .padding(.bottom, 3)
        VStack(alignment: .leading, spacing: 11) {
            Toggle(isOn: Binding(get: { loginItem.isEnabled }, set: { loginItem.setEnabled($0) })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Launch at login").fontWeight(.medium)
                    Text("Open Inkpluck in the menu bar when you sign in.").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            if loginItem.requiresApproval {
                Text("Allow Inkpluck in Login Items to finish setup.").font(.caption)
                HStack {
                    Button("Open Login Items", action: loginItem.openSystemSettings)
                    Button("Cancel Request") { loginItem.setEnabled(false) }
                }
            }
            if let error = loginItem.errorMessage { Text(verbatim: error).font(.callout).foregroundStyle(.red) }
            Divider()
            Toggle(isOn: Binding(get: { model.automaticCollection }, set: { enabled in
                Task { await model.setAutomaticCollection(enabled) }
            })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Automatically collect copied images").fontWeight(.medium)
                    Text(model.historyNeedsRepair ? "Repair history in Storage before turning on collection." :
                            model.automaticCollection ? "Add new clipboard images to history while Inkpluck is running." :
                            "Collection is paused.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .disabled(!model.historySettingsReady || model.isChangingHistory)
            if model.automaticCollection && !model.backgroundAccessAllowed {
                Button("Open Clipboard Settings", action: model.requestHistoryAccess)
                    .buttonStyle(.link)
                    .help("Choose Allow for Inkpluck in Paste from Other Apps.")
            }
            Divider()
            Toggle(isOn: Binding(get: { updates?.automaticChecks ?? false },
                                 set: { updates?.setAutomaticChecks($0) })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Automatically check for updates").fontWeight(.medium)
                    Text(updates == nil ? "This build is updated by rebuilding from source." :
                            "Check daily while Inkpluck is running. You choose when to install.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .accessibilityLabel("Automatically check for updates")
            .disabled(updates == nil)
        }
        .modifier(SettingsGroup())
    }
}

private struct StorageSettingsView: View {
    let model: PanelModel
    @State private var showingCustom = false
    @State private var customText = ""
    @State private var validationError = false
    @State private var frozenEntries: [HistoryEntry]?
    @FocusState private var editingCustom: Bool

    private let presets = [10, 20, 50, 100]

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("History usage").font(.caption).foregroundStyle(.secondary)
                Text(model.historySettingsReady ? imageCount(model.historyEntries.count) :
                        (model.historyNotice == nil ? "Loading history…" : "History unavailable"))
                    .font(.title2.bold())
                if model.historyNeedsRepair {
                    Text("Your saved images and edits are still on this Mac.").font(.callout).foregroundStyle(.secondary)
                } else if !model.historySettingsReady, let notice = model.historyNotice {
                    Text(verbatim: notice).font(.callout).foregroundStyle(.secondary)
                }
                if model.historyCleanupPending {
                    Text(model.historyEntries.isEmpty ? "History cleanup is pending. Try Clear History again." : "History cleanup is pending.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if let bytes = model.storageBytes {
                    Text("\(bytes.formatted(.byteCount(style: .file, spellsOutZero: false))) on this Mac")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let frozenEntries, !frozenEntries.elementsEqual(model.historyEntries, by: { $0.id == $1.id }) {
                    Text("Numbers still use the original order (1–\(frozenEntries.count)).")
                        .font(.caption).foregroundStyle(.secondary)
                } else if model.historyEntries.count > 1 {
                    Text("#1 is newest · #\(model.historyEntries.count) is oldest")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !model.historyEntries.isEmpty {
                ZStack {
                    ForEach(model.historyEntries.prefix(3).reversed().enumerated(), id: \.element.id) { index, entry in
                        if let thumbnail = entry.thumbnail {
                            Image(decorative: thumbnail, scale: 1)
                                .resizable().scaledToFill().frame(width: 70, height: 40).clipped()
                                .background(.background).clipShape(RoundedRectangle(cornerRadius: 3))
                                .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(.separator) }
                                .rotationEffect(.degrees(Double(index - 1) * 6))
                                .offset(x: CGFloat(index - 1) * 13, y: CGFloat(index - 1) * 3)
                        }
                    }
                }
                .frame(width: 105, height: 65)
                .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 65)

        if model.historyNeedsRepair {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Repair history").fontWeight(.medium)
                    Text("Restore your saved images and edits. You can turn collection back on in General.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button(model.isChangingHistory ? "Repairing…" : "Repair History") {
                    Task { await model.repairHistory() }
                }
                .fixedSize()
                .disabled(model.isChangingHistory)
                .accessibilityIdentifier("repairHistory")
            }
            .modifier(SettingsGroup())
        }

        VStack(alignment: .leading, spacing: 7) {
            Text("Image limit").fontWeight(.medium)
            Text("Keep the most recently copied images.").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(presets, id: \.self) { limit in
                    choice(Text(limit, format: .number), selected: model.imageLimit == limit && !showingCustom) {
                        showingCustom = false
                        validationError = false
                        Task { await model.requestImageLimit(limit) }
                    }
                }
                choice(Text("Custom…"), selected: showingCustom || !presets.contains(model.imageLimit)) {
                    validationError = false
                    showingCustom.toggle()
                    editingCustom = showingCustom
                }
            }
            Text(model.imageLimit == 20 ? "Current limit: 20 images (default)" : "Current limit: \(imageCount(model.imageLimit))")
                .font(.caption).foregroundStyle(.secondary)
            if model.needsHistoryTrim {
                Text("Your existing images are still here. Review the trim to save new images.")
                    .font(.callout)
                Button("Review Trim to \(HistorySettings.imageLimits.upperBound)…") {
                    Task { await model.requestImageLimit(HistorySettings.imageLimits.upperBound) }
                }
            }
            if showingCustom {
                HStack(spacing: 7) {
                    Text("Custom limit (1–\(HistorySettings.imageLimits.upperBound))")
                    TextField("Images", text: $customText)
                        .accessibilityLabel("Custom image limit")
                        .frame(width: 100)
                        .focused($editingCustom)
                        .onSubmit(applyCustom)
                        .onChange(of: customText) { _, _ in validationError = false }
                    Button("Apply", action: applyCustom)
                }
                if validationError {
                    Text("Enter a whole number from 1 to \(HistorySettings.imageLimits.upperBound).").font(.caption).foregroundStyle(.red)
                }
            }
        }
        .modifier(SettingsGroup())
        .disabled(!model.historySettingsReady || model.isChangingHistory)
        .onAppear { customText = String(model.imageLimit) }
        .onChange(of: model.imageLimit) { _, limit in
            customText = String(limit)
            showingCustom = false
            validationError = false
        }
        HistoryCleanupView(model: model, frozenEntries: $frozenEntries)
    }

    private func choice(_ title: Text, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            title.padding(.horizontal, 8).padding(.vertical, 4)
                .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(selected ? Color.accentColor : Color(nsColor: .separatorColor)) }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func applyCustom() {
        let digits = customText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }), let limit = Int(digits),
              HistorySettings.imageLimits.contains(limit) else {
            validationError = true
            editingCustom = true
            return
        }
        validationError = false
        Task {
            await model.requestImageLimit(limit)
            if model.imageLimit == limit && model.storageConfirmation == nil && model.settingsError == nil {
                showingCustom = false
            }
        }
    }
}

private struct HistoryCleanupView: View {
    let model: PanelModel
    @Binding var frozenEntries: [HistoryEntry]?
    @State private var mode: CustomClearMode = .single
    @State private var start = ""
    @State private var end = ""
    @State private var narrow = false
    @FocusState private var editingStart: Bool

    private var available: Int { frozenEntries?.count ?? model.historyEntries.count }

    var body: some View {
        let input = validatedInput
        let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                            : AnyLayout(HStackLayout(spacing: 8))
        VStack(alignment: .leading, spacing: 8) {
            layout {
                HStack(spacing: 8) {
                    Text("Clear Custom").fontWeight(.medium).fixedSize()
                    CustomClearPicker(mode: $mode, rangeAvailable: available > 1) { editingStart = true }
                }
                HStack(spacing: 6) {
                    if mode == .single {
                        TextField("Enter number", text: captureOnEdit($start))
                            .focused($editingStart)
                            .accessibilityLabel("Image number")
                            .accessibilityIdentifier("clearCustomNumber")
                    } else {
                        TextField("Start", text: captureOnEdit($start))
                            .focused($editingStart)
                            .accessibilityLabel("Start")
                            .accessibilityIdentifier("clearCustomStart")
                        Text("to").foregroundStyle(.secondary)
                        TextField("End", text: captureOnEdit($end))
                            .accessibilityLabel("End")
                            .accessibilityIdentifier("clearCustomEnd")
                    }
                    Button("Clear…", action: review)
                        .fixedSize()
                        .accessibilityLabel("Clear custom images")
                        .accessibilityIdentifier("clearCustomImages")
                        .disabled(input.numbers == nil)
                }
                .onSubmit(review)
            }
            .disabled(model.historyEntries.isEmpty)
            .onGeometryChange(for: Bool.self) { $0.size.width < 380 } action: { narrow = $0 }
            if let error = input.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            Divider()
            HStack(spacing: 8) {
                Text("Clear entire history").fontWeight(.medium)
                Spacer(minLength: 4)
                Button("Clear History…", role: .destructive) {
                    Task { await model.requestClearHistory() }
                }
                .foregroundStyle(.red)
                .fixedSize()
                .accessibilityIdentifier("clearEntireHistory")
                .disabled(model.historyEntries.isEmpty && !model.historyCleanupPending)
            }
        }
        .modifier(SettingsGroup())
        .disabled(!model.historySettingsReady || model.isChangingHistory)
        .onChange(of: mode) { resetInput() }
        .onChange(of: model.historyEntries.count) {
            if model.historyEntries.isEmpty { resetInput() }
            if available < 2 { mode = .single }
        }
        .sheet(isPresented: Binding(get: { model.storageConfirmation != nil }, set: { _ in })) {
            if let proposal = model.storageConfirmation {
                StorageChangeSheet(model: model, proposal: proposal) {
                    resetInput()
                    Task { await model.confirmStorageChange() }
                }
                .id(proposal.id)
                .interactiveDismissDisabled()
                // Quitting, for example to install an update, doesn't wait for an answer. The change is then not made.
                .presentationPreventsAppTermination(false)
            }
        }
    }

    // Capture at the actual edit, before a clipboard capture can reorder the next render.
    private func captureOnEdit(_ field: Binding<String>) -> Binding<String> {
        Binding(get: { field.wrappedValue }, set: { text in
            if frozenEntries == nil && !text.isEmpty { frozenEntries = model.historyEntries }
            field.wrappedValue = text
            if start.isEmpty && end.isEmpty {
                frozenEntries = nil
                if available < 2 { mode = .single }
            }
        })
    }

    private var validatedInput: (numbers: ClosedRange<Int>?, error: String?) {
        func number(_ text: String) -> Int? {
            guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(text)
        }
        let first = number(start), last = number(end)
        let maxStart = mode == .range ? available - 1 : available
        if !start.isEmpty, first.map({ $0 > 0 && $0 <= maxStart }) != true {
            return (nil, "Enter a whole number from 1 to \(maxStart).")
        }
        if mode == .single { return (first.map { $0...$0 }, nil) }
        if !end.isEmpty, last.map({ $0 > 1 && $0 <= available }) != true {
            return (nil, "Enter an end number from 2 to \(available).")
        }
        guard let first, let last else { return (nil, nil) }
        guard first < last else { return (nil, "End must be greater than Start.") }
        return (first...last, nil)
    }

    private func review() {
        guard let numbers = validatedInput.numbers, let frozenEntries else { return }
        model.requestClearCustom(numbers, in: frozenEntries)
        if model.settingsError != nil { resetInput() }
    }

    private func resetInput() {
        start = ""
        end = ""
        frozenEntries = nil
        if available < 2 { mode = .single }
    }
}

private enum CustomClearMode: CaseIterable {
    case single, range

    var title: LocalizedStringKey { self == .single ? "Single Image" : "Range" }
}

private struct CustomClearPicker: View {
    @Binding var mode: CustomClearMode
    let rangeAvailable: Bool
    let focusInput: () -> Void
    @State private var isOpen = false
    @State private var keyboardNavigation = false
    @State private var hovered: CustomClearMode?
    @State private var choseMode = false
    @FocusState private var focused: CustomClearMode?

    var body: some View {
        Button {
            let event = NSApp.currentEvent?.type
            keyboardNavigation = event == .keyDown || event == .keyUp
            hovered = nil
            choseMode = false
            isOpen.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(mode.title)
                    .fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8).frame(width: 117, height: 25)
            .background(Color(nsColor: .controlColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear Custom mode")
        .accessibilityValue(Text(mode.title))
        .accessibilityIdentifier("clearCustomMode")
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            VStack(spacing: 2) {
                ForEach(CustomClearMode.allCases, id: \.self) { choice in
                    Button { choose(choice) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.tint)
                                .opacity(mode == choice ? 1 : 0).accessibilityHidden(true)
                            Text(choice.title)
                                .fixedSize()
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 7).frame(height: 25)
                        .background(.primary.opacity(mode == choice || hovered == choice ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focused($focused, equals: choice)
                    .focusEffectDisabled()
                    .overlay {
                        if keyboardNavigation && focused == choice {
                            RoundedRectangle(cornerRadius: 5).strokeBorder(.tint).allowsHitTesting(false)
                        }
                    }
                    .onHover { inside in
                        if inside { hovered = choice }
                        else if hovered == choice { hovered = nil }
                    }
                    .accessibilityAddTraits(mode == choice ? .isSelected : [])
                    .accessibilityIdentifier(choice == .single ? "clearCustomSingleMode" : "clearCustomRangeMode")
                    .disabled(choice == .range && !rangeAvailable)
                }
            }
            .padding(5).frame(width: 137)
            .background(Color(nsColor: .windowBackgroundColor))
            .presentationBackground(Color(nsColor: .windowBackgroundColor))
            .onAppear { focused = mode }
            .onDisappear { if choseMode { focusInput() } }
            .onMoveCommand { direction in
                if rangeAvailable, direction == .up || direction == .down {
                    keyboardNavigation = true
                    focused = (focused ?? mode) == .single ? .range : .single
                }
            }
            .onKeyPress(.tab) { keyboardNavigation = true; return .ignored }
            .onKeyPress(.return) {
                choose(focused ?? mode)
                return .handled
            }
            .onExitCommand { isOpen = false }
        }
    }

    private func choose(_ choice: CustomClearMode) {
        guard choice == .single || rangeAvailable else { return }
        choseMode = true
        mode = choice
        isOpen = false
    }
}

private struct SettingsGroup: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator).allowsHitTesting(false) }
    }
}

private func imageCount(_ count: Int) -> String {
    count == 1 ? "1 image" : "\(count.formatted()) images"
}

private struct StorageChangeSheet: View {
    let model: PanelModel
    let proposal: StorageConfirmation
    let confirm: () -> Void
    @FocusState private var focusCancel: Bool
    private var count: Int { proposal.removedCount }
    private var change: HistoryChange { proposal.plan.change }

    var body: some View {
        VStack(alignment: .center, spacing: 12) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable().frame(width: 48, height: 48).accessibilityHidden(true)
            Text(title).font(.headline)
            Text(message).font(.callout).multilineTextAlignment(.center)
            if case .clearCustom = change {
                let entries = proposal.numberedEntries
                VStack(alignment: .leading, spacing: 4) {
                    if entries.count > 3, let first = entries.first, let last = entries.last {
                        preview(first)
                        Text("\(imageCount(entries.count - 2)) between").font(.caption).foregroundStyle(.secondary)
                        preview(last)
                    } else {
                        ForEach(entries) { item in preview(item) }
                    }
                }
            }
            HStack {
                Button("Cancel", role: .cancel, action: model.cancelStorageChange)
                    .keyboardShortcut(.defaultAction).focused($focusCancel)
                    .accessibilityIdentifier("cancelStorageChange")
                Button(actionTitle, role: .destructive, action: confirm)
                    .buttonStyle(.borderedProminent).tint(.red)
                    .accessibilityIdentifier("confirmStorageChange")
            }
            .disabled(model.isChangingHistory)
        }
        .padding(20)
        .frame(width: 330)
        .background(Color(nsColor: .windowBackgroundColor))
        .presentationBackground(Color(nsColor: .windowBackgroundColor))
        .onAppear { focusCancel = true }
        .background {
            ConfirmationEscapeShortcut { if !model.isChangingHistory { model.cancelStorageChange() } }
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func preview(_ item: NumberedHistoryEntry) -> some View {
        HStack(spacing: 8) {
            Group {
                if let thumbnail = item.entry.thumbnail {
                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .frame(width: 48, height: 30)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            .accessibilityHidden(true)
            Text("#\(item.number)").font(.callout.bold())
            Text(item.entry.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(.callout).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var actionTitle: String {
        switch change {
        case .clearCustom: count == 1 ? "Clear Image" : "Clear \(count.formatted()) Images"
        case .clear: "Clear History"
        case .limit: "Remove \(imageCount(count))"
        }
    }

    private var title: String {
        switch change {
        case .clearCustom(let numbers):
            count == 1 ? "Clear image #\(numbers.lowerBound)?" : "Clear images #\(numbers.lowerBound)–#\(numbers.upperBound)?"
        case .clear: "Clear entire history?"
        case .limit: count == 1 ? "Remove the oldest image?" : "Remove the \(count.formatted()) oldest images?"
        }
    }

    private var message: String {
        switch change {
        case .limit(let limit):
            "Keep the newest \(imageCount(limit)). The removed images’ saved selections and text edits will also be deleted."
        case .clearCustom:
            count == 1 ? "This saved image and its edits will be removed." : "These \(imageCount(count)) and their edits will be removed."
        case .clear:
            count == 0 ? "This removes files left by an interrupted save or deletion. The open screenshot will close."
                       : "This deletes all \(imageCount(count)) and their saved edits from history. The open screenshot will close."
        }
    }
}

/// Handle Escape even when a confirmation sheet has no SwiftUI keyboard-focus target.
private struct ConfirmationEscapeShortcut: NSViewRepresentable {
    let cancel: () -> Void

    final class Receiver: NSView {
        var cancel: (() -> Void)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.keyCode == 53, event.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty,
                  let cancel else { return super.performKeyEquivalent(with: event) }
            cancel()
            return true
        }
    }

    func makeNSView(context: Context) -> Receiver { Receiver() }
    func updateNSView(_ view: Receiver, context: Context) { view.cancel = cancel }
    static func dismantleNSView(_ view: Receiver, coordinator: ()) { view.cancel = nil }
}
