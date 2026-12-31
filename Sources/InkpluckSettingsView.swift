import AppKit
import SwiftUI

@MainActor
protocol UpdateChecking: AnyObject {
    var canCheck: Bool { get }
    /// The version of an update that a scheduled check found.
    var availableUpdate: String? { get }
    var didJustUpdate: Bool { get }
    var automaticChecks: Bool { get }
    func setAutomaticChecks(_ enabled: Bool)
    func check()
    func acknowledgeUpdate()
}

struct InkpluckSettingsView: View {
    let model: PanelModel
    let preferences: Preferences
    let clips: ClipHistory
    let loginItem: LoginItem
    let navigation: SettingsNavigation
    var updates: (any UpdateChecking)?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                paneButton(.general, title: "General")
                paneButton(.storage, title: "Storage")
                paneButton(.privacy, title: "Privacy")
            }
            .padding(.vertical, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch navigation.pane {
                    case .general:
                        GeneralSettingsView(model: model, preferences: preferences, loginItem: loginItem, updates: updates)
                    case .storage:
                        StorageSettingsView(storage: StorageSettings(model: model, preferences: preferences, clips: clips))
                    case .privacy:
                        PrivacySettingsView(preferences: preferences)
                    }
                    if let error = model.settingsError {
                        Text(verbatim: error).foregroundStyle(Glass.danger).padding(.horizontal, 16)
                    }
                }
                .padding(EdgeInsets(top: 4, leading: 14, bottom: 16, trailing: 14))
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(Glass.ink)
        .background(Glass.canvas)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            model.startHistory()
            loginItem.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem.refresh()
        }
    }

    private func paneButton(_ pane: SettingsPane, title: LocalizedStringKey) -> some View {
        let selected = navigation.pane == pane
        return Button(title) {
            guard !selected else { return }
            model.cancelStorageChange()
            navigation.pane = pane
        }
        .buttonStyle(PanelButtonStyle(kind: selected ? .second : .quiet, small: true))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Settings that belong together, with a line between them.
private struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(spacing: 0) {
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    row.padding(.horizontal, 16).padding(.vertical, 11).frame(maxWidth: .infinity, alignment: .leading)
                    if row.id != rows.last?.id { Divider() }
                }
            }
        }
        .toggleStyle(.switch)
        .background(.background, in: shape)
        .overlay { shape.strokeBorder(.separator).allowsHitTesting(false) }
    }
}

/// A setting's name, with at most one quiet line under it.
struct SettingsLabel: View {
    private let title: LocalizedStringKey
    private let note: Text?
    private let isProblem: Bool

    init(_ title: LocalizedStringKey, note: Text? = nil, isProblem: Bool = false) {
        self.title = title
        self.note = note
        self.isProblem = isProblem
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).fontWeight(.medium)
            if let note {
                note.font(.system(size: 12)).foregroundStyle(isProblem ? Glass.danger : Glass.quietInk)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: General

private struct GeneralSettingsView: View {
    let model: PanelModel
    @Bindable var preferences: Preferences
    let loginItem: LoginItem
    let updates: (any UpdateChecking)?

    var body: some View {
        if model.historySettingsReady && !model.automaticCollection {
            SettingsCard {
                HStack(spacing: 16) {
                    SettingsLabel("\(model.pauseText)")
                    Button("Resume") { Task { await model.setAutomaticCollection(true) } }
                        .buttonStyle(PanelButtonStyle(small: true))
                        .disabled(model.isChangingHistory)
                        .accessibilityIdentifier("resumeSaving")
                }
            }
        } else if model.automaticCollection && !model.backgroundAccessAllowed {
            SettingsCard {
                HStack(spacing: 16) {
                    SettingsLabel("Inkpluck can’t see what you copy",
                                  note: Text("Find Paste from Other Apps, and choose Allow for Inkpluck."))
                    Button("Open Clipboard Settings", action: model.requestHistoryAccess)
                        .buttonStyle(PanelButtonStyle(small: true))
                }
            }
        }
        SettingsCard {
            ShortcutRecorder(preferences: preferences)
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: Binding(get: { loginItem.isEnabled }, set: { loginItem.setEnabled($0) })) {
                    SettingsLabel("Open at login", note: loginNote, isProblem: loginItem.errorMessage != nil)
                }
                if loginItem.requiresApproval {
                    HStack {
                        Button("Open Login Items", action: loginItem.openSystemSettings)
                        Button("Cancel Request") { loginItem.setEnabled(false) }
                    }
                    .buttonStyle(PanelButtonStyle(small: true))
                }
            }
            Toggle(isOn: $preferences.opensPaneOnHover) { SettingsLabel("Show the side pane when I point at a row") }
            Toggle(isOn: $preferences.startsWithNewestPicture) {
                SettingsLabel("Start with my newest picture open", note: Text("When the last thing you copied is a picture"))
            }
            Toggle(isOn: Binding(get: { updates?.automaticChecks ?? false }, set: { updates?.setAutomaticChecks($0) })) {
                SettingsLabel("Check for updates",
                              note: updates == nil ? Text("This build is updated by rebuilding from source.") : nil)
            }
            .disabled(updates == nil)
        }
    }

    private var loginNote: Text? {
        if let error = loginItem.errorMessage { Text(verbatim: error) }
        else if loginItem.requiresApproval { Text("Allow Inkpluck in Login Items to finish.") }
        else { nil }
    }
}

// MARK: Storage

/// What the Storage pane changes. Anything that removes items asks first.
@MainActor
@Observable
final class StorageSettings {
    enum Removal: Equatable {
        case pictures(Int), texts(Int, newLimit: Int), old(Int, KeepTime)
        case everything(pictures: Int, texts: Int, unreadable: Bool = false)
    }

    let model: PanelModel
    let preferences: Preferences
    let clips: ClipHistory
    private var asked: Removal?
    /// The pictures that were pinned when it asked about old items.
    @ObservationIgnored private var pinned: Set<UUID> = []
    /// Whether it is looking for old items. That waits until copied pictures have been saved, which can take seconds.
    private(set) var isLooking = false
    /// Whether Clear Everything asks again because history was busy when the user answered. Nothing was removed then.
    private(set) var historyWasBusy = false

    init(model: PanelModel, preferences: Preferences, clips: ClipHistory) {
        self.model = model
        self.preferences = preferences
        self.clips = clips
    }

    /// What the user is asked about now. For pictures the model asks, also once more when they have changed on disk meanwhile.
    var removal: Removal? {
        guard let plan = model.storageConfirmation else {
            // While an update is being installed the pictures can't be cleared, and Inkpluck is about to quit.
            if case .everything = asked, model.finishingUpdate { return nil }
            return asked
        }
        let count = plan.affectedIDs.count
        return plan.change == .clear ? .everything(pictures: count, texts: clips.clips.count, unreadable: clips.hasUnreadable) : .pictures(count)
    }

    func limitPictures(to limit: Int) async {
        await model.requestImageLimit(limit)
        rememberImageLimit(limit)
    }

    /// Remembers a limit for pictures once it has been saved beside them, where it counts, and nothing waits for an answer.
    private func rememberImageLimit(_ limit: Int) {
        if model.storageConfirmation == nil, model.imageLimit == limit { preferences.chosenImageLimit = limit }
    }

    func limitTexts(to limit: Int) {
        let extra = clips.clips.count { $0.pin == nil } - limit
        if extra > 0 { asked = .texts(extra, newLimit: limit) } else { preferences.textLimit = limit }
    }

    func keep(for time: KeepTime) async {
        let old = await oldItems(for: time)
        if old.isEmpty { await save(time) } else { ask(about: old, time) }
    }

    private func oldItems(for time: KeepTime) async -> [ClipboardItem] {
        isLooking = true
        defer { isLooking = false }
        // Another running copy may have pinned or copied some since the lists were read, and 1.0.0 may have dropped pins.
        _ = await model.refreshHistory()
        clips.refresh()
        return time.oldItems(in: model, clips)
    }

    /// A question that is already on screen stays.
    private func ask(about old: [ClipboardItem], _ time: KeepTime) {
        guard removal == nil else { return }
        asked = .old(old.count, time)
        pinned = Set(model.historyEntries.filter { $0.pin != nil }.map(\.id))
    }

    /// Remembers the choice once it has been saved beside the images, where it counts.
    private func save(_ time: KeepTime) async {
        await model.setKeepTime(time)
        if model.keepTime == time { preferences.chosenKeepTime = time }
    }

    /// The time the user chose, if 1.0.0 or a repair has dropped it since, together with the pins. Nothing goes for its age
    /// until the user chooses again.
    var droppedKeepTime: KeepTime? {
        guard model.historySettingsReady, !model.hasKeepTime, let chosen = preferences.chosenKeepTime, chosen != .forever else {
            return nil
        }
        return chosen
    }

    func clearEverything() {
        historyWasBusy = false
        asked = .everything(pictures: model.historyEntries.count, texts: clips.clips.count, unreadable: clips.hasUnreadable)
    }

    /// What the question says below it.
    func details(of removal: Removal) -> String {
        guard historyWasBusy, case .everything = removal else { return removal.details }
        return "History is being updated, so nothing was removed. Try again in a moment. " + removal.details
    }

    func cancel() {
        historyWasBusy = false
        asked = nil
        model.cancelStorageChange()
    }

    func confirm() async {
        guard let removal else { return }
        historyWasBusy = false
        asked = nil
        switch removal {
        case .pictures:
            let plan = model.storageConfirmation
            await model.confirmStorageChange()
            if case .limit(let limit)? = plan?.change { rememberImageLimit(limit) }
        case .texts(_, let limit):
            preferences.textLimit = limit
            clips.trim(to: limit)
        case .old(let count, let time):
            // Once the time is saved, everything old goes within a minute. So it asks again if that is more than the question
            // said, or if a picture that was pinned then is among it. 1.0.0 may have dropped the pins.
            let old = await oldItems(for: time)
            guard old.count <= count, pinned.isDisjoint(with: old.map(\.id)) else { return ask(about: old, time) }
            await save(time)
            await model.keepTime.removeOldItems(from: model, clips, keeping: pinned)
        case .everything:
            // The pictures go first, as their change can be refused, fail or ask again. The texts go only once the pictures have,
            // and only those there were when the user answered, also those another running copy had saved by then. A text
            // copied meanwhile stays.
            clips.refresh()
            let newest = clips.clips.map(\.date).max()
            if model.storageConfirmation == nil { await model.requestClearHistory() }
            let waiting = model.storageConfirmation
            if await model.confirmStorageChange() {
                clips.removeAll(upTo: newest)
            } else if waiting == nil || model.storageConfirmation == waiting {
                // History was busy, so nothing went. The question stays, and says so.
                if waiting == nil { asked = removal }
                historyWasBusy = true
            }
        }
    }
}

struct StorageSettingsView: View {
    @State var storage: StorageSettings

    private var model: PanelModel { storage.model }
    private var clips: ClipHistory { storage.clips }

    var body: some View {
        // A change of the pictures and the look for old items can both end in a question. Nothing else may ask one until then.
        let isBusy = model.isChangingHistory || storage.isLooking
        let canChangePictures = model.historySettingsReady && !isBusy
        let isEmpty = model.historyEntries.isEmpty && clips.clips.isEmpty && !model.historyCleanupPending && !clips.hasUnreadable
        if model.historyNeedsRepair {
            SettingsCard {
                HStack(spacing: 16) {
                    SettingsLabel("Repair history", note: Text("""
                        Your pictures and edits are still on this Mac. Repair them, then choose Resume in General.
                        """))
                    Button(model.isChangingHistory ? "Repairing…" : "Repair History") { Task { await model.repairHistory() } }
                        .buttonStyle(PanelButtonStyle(small: true))
                        .disabled(model.isChangingHistory)
                        .accessibilityIdentifier("repairHistory")
                }
            }
        } else if model.needsHistoryTrim {
            SettingsCard {
                HStack(spacing: 16) {
                    SettingsLabel("More than \(model.imageLimit) pictures", note: overLimitNote)
                    Button("Remove the Oldest…") { limitPictures(to: model.imageLimit) }
                        .buttonStyle(PanelButtonStyle(small: true))
                        .disabled(!canChangePictures)
                }
            }
        }
        ForEach(notes, id: \.self) { Text(verbatim: $0).foregroundStyle(Glass.quietInk).padding(.horizontal, 16) }
        SettingsCard {
            LimitRow(title: "Keep text, links and files", limit: storage.preferences.textLimit, choices: [50, 100, 200, 500],
                     range: Preferences.textLimits, change: storage.limitTexts)
                .disabled(!clips.isReady || isBusy)
            LimitRow(title: "Keep pictures", limit: model.imageLimit, choices: [10, 20, 50, 100],
                     range: HistorySettings.imageLimits, change: limitPictures)
                .disabled(!canChangePictures)
            HStack(spacing: 8) {
                SettingsLabel("Keep items for", note: keepTimeNote)
                ChoiceMenu(title: "Keep items for", choice: model.keepTime.name) {
                    ForEach(KeepTime.allCases, id: \.self) { time in
                        Toggle(time.name, isOn: Binding(get: { time == model.keepTime }, set: { _ in Task { await storage.keep(for: time) } }))
                    }
                }
            }
            .disabled(!canChangePictures || !clips.isReady)
            UsageBar(title: "Pictures", bytes: model.storageBytes, total: usedBytes)
            UsageBar(title: "Text, links and files", bytes: clips.isReady ? clips.usedBytes : nil, total: usedBytes)
            Text("Pinned items are always kept. Except for pictures, Inkpluck only remembers where copied files are.")
                .font(.system(size: 12)).foregroundStyle(Glass.quietInk)
            Button(action: storage.clearEverything) { Text("Clear Everything…").foregroundStyle(Glass.danger) }
                .buttonStyle(PanelButtonStyle(small: true))
                .disabled(!canChangePictures || isEmpty)
                .accessibilityIdentifier("clearEverything")
        }
        .alert(storage.removal?.question ?? "", isPresented: Binding(get: { storage.removal != nil }, set: { _ in }),
               presenting: storage.removal) { removal in
            // At once, so that when the alert closes the question is already gone, or says why it stays.
            Button(removal.button, role: .destructive) { Task.immediate { await storage.confirm() } }
            Button("Cancel", role: .cancel, action: storage.cancel)
        } message: { removal in
            Text(verbatim: storage.details(of: removal))
        }
    }

    private var usedBytes: Int64 { (model.storageBytes ?? 0).addingSize(clips.usedBytes) }

    private var keepTimeNote: Text? {
        storage.droppedKeepTime.map { Text("Your choice, \($0.name), was reset. Choose again.") }
    }

    /// Below the largest limit, keeping more pictures saves new ones too.
    private var overLimitNote: Text {
        model.imageLimit < HistorySettings.imageLimits.upperBound
            ? Text("They are all still here. New ones are saved once the oldest are removed or you keep more.")
            : Text("They are all still here. New ones are saved once the oldest are removed.")
    }

    /// What keeps items from being shown, saved or removed.
    private var notes: [String] {
        var notes: [String] = []
        if !model.historySettingsReady, !model.historyNeedsRepair, let notice = model.historyNotice { notes.append(notice) }
        if let notice = clips.notice { notes.append(notice) }
        if model.historyCleanupPending {
            let retry = model.historyEntries.isEmpty ? "Choose Clear Everything to try again."
                                                     : "Inkpluck tries again when it next opens."
            notes.append("Some deleted pictures are still on this Mac. " + retry)
        }
        return notes
    }

    private func limitPictures(to limit: Int) { Task { await storage.limitPictures(to: limit) } }
}

/// How many items to keep: the usual numbers in a menu, or a number typed in its place.
struct LimitRow: View {
    let title: LocalizedStringKey
    let limit: Int
    let choices: [Int]
    let range: ClosedRange<Int>
    let change: (Int) -> Void
    @State var isTyping = false
    @State private var typed = ""
    @State private var isInvalid = false
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            let hint = Text(verbatim: "A number from \(range.lowerBound) to \(range.upperBound)")
            SettingsLabel(title, note: isTyping ? hint : nil, isProblem: isInvalid)
            if isTyping {
                TextField("Number", text: $typed)
                    .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 64)
                    .focused($isFocused)
                    .onAppear { isFocused = true }
                    .onChange(of: typed) { isInvalid = false }
                    .onSubmit(apply)
                    .onExitCommand { isTyping = false }
                Button("Set", action: apply).buttonStyle(PanelButtonStyle(small: true))
            } else {
                ChoiceMenu(title: title, choice: limit.formatted()) {
                    ForEach(Set(choices + [limit]).sorted(), id: \.self) { choice in
                        Toggle(isOn: Binding(get: { choice == limit }, set: { _ in change(choice) })) {
                            Text(choice, format: .number)
                        }
                    }
                    Divider()
                    Button("Custom…") {
                        typed = String(limit)
                        isInvalid = false
                        isTyping = true
                    }
                }
            }
        }
    }

    private func apply() {
        guard let number = Int(typed.trimmingCharacters(in: .whitespaces)), range.contains(number) else {
            isInvalid = true
            isFocused = true
            return
        }
        isTyping = false
        change(number)
    }
}

/// The right side of a setting with a few choices.
private struct ChoiceMenu<Content: View>: View {
    let title: LocalizedStringKey
    let choice: String
    @ViewBuilder let content: Content

    var body: some View {
        Menu {
            content
        } label: {
            Text("\(choice) \(Image(systemName: "chevron.down"))")
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(PanelButtonStyle(small: true))
        .accessibilityLabel(title)
        .accessibilityValue(choice)
    }
}

/// How much space one kind of item takes, next to the other.
private struct UsageBar: View {
    let title: LocalizedStringKey
    let bytes: Int64?
    let total: Int64

    var body: some View {
        let size = bytes.map { $0.formatted(.byteCount(style: .file, spellsOutZero: false)) } ?? "–"
        VStack(spacing: 8) {
            HStack {
                SettingsLabel(title)
                Text(verbatim: size).foregroundStyle(Glass.quietInk)
            }
            Capsule().fill(Glass.button).frame(height: 6).overlay {
                GeometryReader { area in
                    if let bytes, bytes > 0 {
                        Capsule().fill(.tint).frame(width: max(6, area.size.width * Double(bytes) / Double(total)))
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(size)
    }
}

// What Inkpluck asks before it removes something.
extension StorageSettings.Removal {
    var question: String {
        switch self {
        case .pictures(let count): count == 1 ? "Remove the oldest picture?" : "Remove the \(count) oldest pictures?"
        case .texts(let count, _): count == 1 ? "Remove the oldest item?" : "Remove the \(count) oldest items?"
        case .old(let count, let time):
            (count == 1 ? "Remove 1 item" : "Remove \(count) items") + " older than \(time.name.lowercased())?"
        case .everything: "Clear everything?"
        }
    }

    var details: String {
        switch self {
        case .pictures: return "Pinned pictures stay. What you selected or edited in the removed ones is deleted too."
        case .texts: return "Pinned items stay. Copied files stay where they are."
        case .old: return "An item’s age counts from when you last copied it. Pinned items stay. Copied files stay where they are."
        case .everything(let pictures, let texts, let hasUnreadable):
            let unreadable = "items that this version can’t show."
            var parts: [String] = []
            if pictures > 0 { parts.append(pictures == 1 ? "1 picture" : "\(pictures) pictures") }
            if texts > 0 { parts.append(texts == 1 ? "1 text, link or file" : "\(texts) texts, links and files") }
            guard !parts.isEmpty else { return "This removes " + (hasUnreadable ? unreadable : "what an earlier deletion left on this Mac.") }
            return "This removes \(parts.joined(separator: " and ")) from Inkpluck, also pinned ones. " +
                "Copied files stay where they are." + (hasUnreadable ? " It also removes " + unreadable : "")
        }
    }

    var button: String {
        switch self {
        case .pictures(let count): count == 1 ? "Remove Picture" : "Remove \(count) Pictures"
        case .texts(let count, _), .old(let count, _): count == 1 ? "Remove Item" : "Remove \(count) Items"
        case .everything: "Clear Everything"
        }
    }
}

// MARK: Privacy

struct PrivacySettingsView: View {
    let preferences: Preferences
    @State private var isAdding = false

    var body: some View {
        SettingsCard {
            SettingsLabel("Don’t save copies from these apps",
                          note: preferences.excludedApps.isEmpty ? Text("No apps. Inkpluck saves copies from all of them.")
                              : Text("Goes by the app in front when you copy. Copies that apps mark as private aren’t saved either."))
            ForEach(preferences.excludedApps.map(AppIdentity.of)) { app in
                HStack(spacing: 10) {
                    app.icon.resizable().scaledToFit().frame(width: 20, height: 20).accessibilityHidden(true)
                    Text(verbatim: app.name).frame(maxWidth: .infinity, alignment: .leading)
                    SymbolButton(symbol: "xmark", name: "Remove \(app.name)", size: 22, symbolSize: 10) {
                        preferences.excludedApps.removeAll { $0 == app.id }
                    }
                }
            }
            Button("Add App…") { isAdding = true }
                .buttonStyle(PanelButtonStyle(small: true))
                .fileImporter(isPresented: $isAdding, allowedContentTypes: [.application], allowsMultipleSelection: true) {
                    preferences.exclude((try? $0.get()) ?? [])
                }
                .fileDialogDefaultDirectory(.applicationDirectory)
                .fileDialogConfirmationLabel("Add")
        }
    }
}

extension Preferences {
    /// Adds apps the user chose, each once.
    func exclude(_ apps: [URL]) {
        for app in apps {
            let isScoped = app.startAccessingSecurityScopedResource()
            defer { if isScoped { app.stopAccessingSecurityScopedResource() } }
            if let id = Bundle(url: app)?.bundleIdentifier, !excludedApps.contains(id) { excludedApps.append(id) }
        }
    }
}
