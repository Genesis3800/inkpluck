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
    func installOfferedUpdate(build: String)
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
        .sheet(isPresented: Binding(get: { model.storageConfirmation != nil }, set: { _ in })) {
            if let proposal = model.storageConfirmation {
                StorageChangeSheet(model: model, count: proposal.removedCount, change: proposal.plan.change)
                    .id(proposal.id)
                    .interactiveDismissDisabled()
            }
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
                    Text(model.automaticCollection ? "Add new clipboard images to history while Inkpluck is running." :
                            "Collection is paused. You can still paste images into Inkpluck.")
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
    @FocusState private var editingCustom: Bool

    private let presets = [10, 20, 50, 100]

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("History usage").font(.caption).foregroundStyle(.secondary)
                Text(model.historySettingsReady ? imageCount(model.historyEntries.count) :
                        (model.historyNotice == nil ? "Loading history…" : "History unavailable"))
                    .font(.title2.bold())
                if !model.historySettingsReady, let notice = model.historyNotice {
                    Text(verbatim: notice).font(.callout).foregroundStyle(.secondary)
                }
                if let bytes = model.storageBytes {
                    Text("\(bytes.formatted(.byteCount(style: .file, spellsOutZero: false))) on this Mac")
                        .font(.callout).foregroundStyle(.secondary)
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
        HistoryCleanupView(model: model)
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
    @State private var enteredCount: String?

    var body: some View {
        let total = model.historyEntries.count
        let defaultCount = min(5, total)
        let text = enteredCount ?? String(defaultCount)
        let count = validCount(text, available: total)
        let title = Text("Clear oldest images").fontWeight(.medium)
        let controls = HStack(spacing: 5) {
            TextField("Count", text: Binding(get: { text }, set: { enteredCount = $0 }))
                .frame(width: 44)
                .accessibilityLabel("Number of oldest images to clear")
                .accessibilityIdentifier("oldestImageCount")
                .help(total > 0 ? "Enter a whole number from 1 to \(total)." : "History is empty.")
            Stepper("Number of oldest images to clear", value: Binding(
                get: { count ?? max(1, defaultCount) }, set: { enteredCount = String($0) }
            ), in: 1...max(1, total))
            .labelsHidden()
            Button(count.map { "Clear \($0.formatted()) Oldest…" } ?? "Clear Oldest…") {
                if let count { Task { await model.requestClearOldest(count) } }
            }
            .accessibilityIdentifier("clearOldestImages")
            .disabled(count == nil)
        }
        .fixedSize()
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    title.fixedSize()
                    Spacer(minLength: 4)
                    controls
                }
                VStack(alignment: .leading, spacing: 5) {
                    title
                    controls
                }
            }
            Divider()
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Clear entire history").fontWeight(.medium)
                    Text("Removes all saved images and their edits.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button("Clear History…", role: .destructive) {
                    Task { await model.requestClearHistory() }
                }
                .foregroundStyle(.red)
                .fixedSize()
            }
        }
        .modifier(SettingsGroup())
        .disabled(!model.historySettingsReady || model.isChangingHistory || total == 0)
        .onChange(of: total) { previous, current in
            if current == 0 {
                enteredCount = nil
            } else if let enteredCount, let value = Int(enteredCount), value <= previous && value > current {
                self.enteredCount = String(current)
            }
        }
    }

    private func validCount(_ text: String, available: Int) -> Int? {
        guard text.utf8.allSatisfy({ (48...57).contains($0) }),
              let count = Int(text), count > 0, count <= available else { return nil }
        return count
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
    let count: Int
    let change: HistoryChange
    @FocusState private var focusCancel: Bool

    var body: some View {
        VStack(alignment: .center, spacing: 12) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable().frame(width: 48, height: 48).accessibilityHidden(true)
            Text(title).font(.headline)
            Text(message).font(.callout).multilineTextAlignment(.center)
            HStack {
                Button("Cancel", role: .cancel, action: model.cancelStorageChange)
                    .keyboardShortcut(.defaultAction).focused($focusCancel)
                Button(change == .clear ? "Clear History" : "Remove \(imageCount(count))", role: .destructive) {
                    Task { await model.confirmStorageChange() }
                }
                .buttonStyle(.borderedProminent).tint(.red)
            }
            .disabled(model.isChangingHistory)
        }
        .padding(20)
        .frame(width: 330)
        .onAppear { focusCancel = true }
        .background {
            ConfirmationEscapeShortcut { if !model.isChangingHistory { model.cancelStorageChange() } }
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private var title: String {
        if change == .clear { return "Clear image history?" }
        return count == 1 ? "Remove the oldest image?" : "Remove the \(count.formatted()) oldest images?"
    }

    private var message: String {
        switch change {
        case .limit(let limit):
            "Keep the newest \(imageCount(limit)). The removed images’ saved selections and text edits will also be deleted."
        case .clearOldest:
            "The removed images’ saved selections and text edits will also be deleted."
        case .clear:
            "This deletes all \(imageCount(count)) and their saved edits from history. The open screenshot will close."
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
