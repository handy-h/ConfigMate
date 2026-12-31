import AppKit
import SwiftUI

/// Editing session for one tool's config file. Draft values are raw
/// config strings; nil means "unset, use the tool default".
@MainActor
final class ConfigToolViewModel: ObservableObject {
    struct FieldState {
        var raw: String?
        var originalRaw: String?
        /// L10n key explaining why the field is read-only, if it is.
        var readOnlyReasonKey: String?
        var isList = false
        var isReadOnly: Bool { readOnlyReasonKey != nil }
        var isDirty: Bool {
            isList
                ? Self.normalized(raw) != Self.normalized(originalRaw)
                : raw != originalRaw
        }

        /// Ignores blank lines so adding an empty list row is not a change.
        private static func normalized(_ raw: String?) -> String? {
            guard let raw else { return nil }
            let lines = raw.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
    }

    @Published private(set) var tool: ConfigTool = .ghostty
    @Published private(set) var existingURLs: [URL] = []
    @Published var selectedURL: URL?
    @Published private(set) var loaded: LoadedConfig?
    @Published private(set) var fieldStates: [String: FieldState] = [:]
    @Published private(set) var statusKey: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var hasBackup = false
    @Published private(set) var themeOptions: [String] = []
    /// True when zsh is selected but ~/.zshrc does not source the snippet.
    @Published private(set) var zshReferenceMissing = false
    @Published private(set) var importCandidates: [ShellImportCandidate] = []
    @Published private(set) var extraNoteKey: String?

    private let home: URL
    private let engine: ConfigEditEngine

    init(home: URL, storeDirectory: URL) {
        self.home = home
        self.engine = ConfigEditEngine(home: home, storeDirectory: storeDirectory)
    }

    var isDirty: Bool { fieldStates.values.contains(where: \.isDirty) }

    /// Dropdown options for a choice-or-text field: installed themes for
    /// Ghostty/Helix, the field's own presets otherwise.
    func options(for field: ConfigFieldDefinition) -> [String] {
        switch tool {
        case .ghostty, .helix:
            return themeOptions
        case .npm, .go, .kitty, .fish, .zsh:
            if case .choiceOrText(let fallback) = field.kind { return fallback }
            return []
        }
    }

    var changes: [String: String?] {
        var result: [String: String?] = [:]
        for (key, state) in fieldStates where state.isDirty {
            result[key] = .some(state.raw)
        }
        return result
    }

    private var diffCacheKey: String?
    private var diffCache: [String] = []

    var applyingError: String? {
        guard let loaded, isDirty else { return nil }
        do {
            _ = try tool.applying(changes: changes, to: loaded.text)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var diffLines: [String] {
        guard let loaded, isDirty else { return [] }
        let key = loaded.hash + String(describing: changes.sorted { $0.key < $1.key })
        if key == diffCacheKey { return diffCache }
        guard let updated = try? tool.applying(changes: changes, to: loaded.text)
        else { return [] }
        let lines = KeyValueDocument.diffLines(old: loaded.text, new: updated)
        diffCacheKey = key
        diffCache = lines
        return lines
    }

    func switchTool(_ newTool: ConfigTool) {
        tool = newTool
        selectedURL = nil
        statusKey = nil
        refresh()
    }

    func refresh() {
        existingURLs = tool.candidateURLs(home: home).filter {
            FileManager.default.fileExists(atPath: $0.path)
        }
        let toolSnapshot = tool
        let homeSnapshot = home
        let scan = Task.detached(priority: .utility) {
            toolSnapshot.themeOptions(home: homeSnapshot)
        }
        Task { [weak self] in
            let options = await scan.value
            guard let self, self.tool == toolSnapshot else { return }
            self.themeOptions = options
        }
        zshReferenceMissing = tool == .zsh && !zshrcReferencesSnippet()
        if selectedURL == nil || !existingURLs.contains(selectedURL!) {
            // Prefer the last existing file in load order: it wins on
            // conflict, so it is the one whose values take effect.
            selectedURL = existingURLs.last ?? tool.defaultCreateURL(home: home)
        }
        loadSelected()
        hasBackup = selectedURL.map {
            engine.latestBackup(toolID: tool.id, for: $0) != nil
        } ?? false
        importCandidates = scanImportCandidates()
    }

    func select(url: URL) {
        selectedURL = url
        statusKey = nil
        loadSelected()
    }

    private func loadSelected(preservingDraft: Bool = false) {
        guard let selectedURL else { return }
        do {
            let loaded = try engine.load(url: selectedURL)
            self.loaded = loaded
            let (values, readOnly) = tool.readValues(text: loaded.text)
            var states: [String: FieldState] = [:]
            for field in tool.fields {
                let raw = values[field.key] ?? nil
                let draft = preservingDraft
                    ? fieldStates[field.key]?.raw : nil
                var fieldState = FieldState(
                    raw: preservingDraft ? draft : raw, originalRaw: raw,
                    readOnlyReasonKey: readOnly[field.key])
                switch field.kind {
                case .textList, .keybindList: fieldState.isList = true
                default: break
                }
                states[field.key] = fieldState
            }
            fieldStates = states
            extraNoteKey = (tool == .ghostty && loaded.text
                .components(separatedBy: "\n")
                .contains { $0.trimmingCharacters(in: .whitespaces)
                    .hasPrefix("config-file") })
                ? "config.ghosttyIncludeNote" : nil
            errorMessage = nil
        } catch {
            loaded = nil
            fieldStates = [:]
            errorMessage = error.localizedDescription
        }
    }

    func setRaw(_ raw: String?, forKey key: String) {
        guard var state = fieldStates[key], !state.isReadOnly else { return }
        state.raw = raw
        fieldStates[key] = state
        statusKey = nil
    }

    func discard() {
        statusKey = nil
        loadSelected()
        importCandidates = scanImportCandidates()
    }

    func save() {
        guard let loaded, isDirty else { return }
        do {
            let updated = try tool.applying(changes: changes, to: loaded.text)
            try engine.save(
                loaded: loaded, newText: updated, toolID: tool.id)
            statusKey = tool.savedStatusKey
            refresh()
        } catch ConfigEditError.externalChange {
            errorMessage = nil
            statusKey = "config.externalChange"
            loadSelected(preservingDraft: true)
        } catch {
            statusKey = nil
            errorMessage = error.localizedDescription
        }
    }

    private func zshrcReferencesSnippet() -> Bool {
        let zshrc = home.appendingPathComponent(".zshrc")
        guard let text = try? String(contentsOf: zshrc, encoding: .utf8)
        else { return false }
        return text.components(separatedBy: "\n").contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.hasPrefix("#")
                && trimmed.contains("configmate/zshrc.zsh")
                && (trimmed.contains("source") || trimmed.hasPrefix("."))
        }
    }

    /// Appends the marked source line to ~/.zshrc (with PreEdit backup).
    func addZshReference() {
        let zshrc = home.appendingPathComponent(".zshrc")
        do {
            let session = try engine.load(url: zshrc)
            var text = session.text
            if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
            text += ShellSnippet.zshReferenceLine + "\n"
            try engine.save(loaded: session, newText: text, toolID: "zshrc")
            statusKey = "config.zshReferenceAdded"
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        zshReferenceMissing = !zshrcReferencesSnippet()
    }

    /// Existing settings found in the user's own shell files that are
    /// not already in the managed snippet.
    private func scanImportCandidates() -> [ShellImportCandidate] {
        let sources: [(URL, ShellSnippet.Shell)]
        switch tool {
        case .fish:
            var urls = [home.appendingPathComponent(".config/fish/config.fish")]
            let confd = home.appendingPathComponent(".config/fish/conf.d")
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: confd, includingPropertiesForKeys: nil)) ?? []
            urls += entries
                .filter { $0.pathExtension == "fish"
                    && $0.lastPathComponent != "configmate.fish" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            sources = urls.map { ($0, .fish) }
        case .zsh:
            sources = [(home.appendingPathComponent(".zshrc"), .zsh)]
        default:
            return []
        }
        var seen = Set<String>()
        var result: [ShellImportCandidate] = []
        for (url, shell) in sources {
            guard let text = try? String(contentsOf: url, encoding: .utf8)
            else { continue }
            for candidate in ShellImport.scan(
                text: text, shell: shell, sourceName: url.lastPathComponent) {
                guard seen.insert(candidate.id).inserted else { continue }
                let existing = fieldStates[candidate.field]?.originalRaw ?? ""
                let existingEntries = existing.split(separator: "\n").map(String.init)
                if existingEntries.contains(candidate.value)
                    || existing == candidate.value { continue }
                result.append(candidate)
            }
        }
        return result
    }

    /// Merges selected candidates into the draft; the user still
    /// reviews the diff and saves explicitly.
    func importSelected(_ selected: [ShellImportCandidate]) {
        var importedScalarFields = Set<String>()
        for candidate in selected {
            if candidate.field == "path" || candidate.field == "alias" {
                let current = fieldStates[candidate.field]?.raw ?? ""
                var entries = current.split(separator: "\n")
                    .map(String.init).filter { !$0.isEmpty }
                if !entries.contains(candidate.value) {
                    entries.append(candidate.value)
                }
                setRaw(entries.joined(separator: "\n"), forKey: candidate.field)
            } else {
                // Never silently overwrite a manual draft or an earlier
                // candidate for the same scalar field.
                guard !importedScalarFields.contains(candidate.field) else { continue }
                let draft = fieldStates[candidate.field]
                if let draft, draft.isDirty,
                   (draft.raw ?? "") != candidate.value { continue }
                importedScalarFields.insert(candidate.field)
                setRaw(candidate.value, forKey: candidate.field)
            }
        }
        importCandidates.removeAll { selected.contains($0) }
        statusKey = "config.importStaged"
    }

    func rollback() {
        guard let loaded,
              let backup = engine.latestBackup(toolID: tool.id, for: loaded.url)
        else { return }
        do {
            try engine.rollback(
                backupURL: backup, loaded: loaded, toolID: tool.id)
            statusKey = "config.rolledBack"
            refresh()
        } catch {
            statusKey = nil
            errorMessage = error.localizedDescription
        }
    }

    func openOriginalFile() {
        guard let loaded, loaded.exists else { return }
        NSWorkspace.shared.open(loaded.resolvedURL)
    }
}

struct ToolConfigView: View {
    @ObservedObject var state: AppState
    @StateObject private var model: ConfigToolViewModel
    @State private var showDiff = false
    @State private var pendingTool: ConfigTool?
    @State private var pendingURL: URL?
    @State private var showRollbackConfirm = false
    @State private var selectedImportIDs: Set<String> = []
    @State private var recordingRow: Int?
    @State private var keyMonitor: Any?
    @State private var scrollProxy: ScrollViewProxy?
    @State private var rowIDs: [String: [UUID]] = [:]

    private func rowID(fieldKey: String, index: Int, count: Int) -> UUID {
        var ids = rowIDs[fieldKey] ?? []
        while ids.count < count { ids.append(UUID()) }
        if ids.count > count { ids = Array(ids.prefix(count)) }
        if ids != (rowIDs[fieldKey] ?? []) {
            DispatchQueue.main.async { rowIDs[fieldKey] = ids }
        }
        return ids.indices.contains(index) ? ids[index] : UUID()
    }

    init(state: AppState) {
        self.state = state
        _model = StateObject(wrappedValue: ConfigToolViewModel(
            home: state.home, storeDirectory: state.store.directory))
    }

    private var chinese: Bool { L10n.isChinese(state.language) }

    var body: some View {
        HStack(spacing: 0) {
            toolList
                .frame(width: 180)
            Divider()
            VStack(spacing: 0) {
                fileHeader
                Divider()
                if !model.importCandidates.isEmpty {
                    importSection
                    Divider()
                }
                form
                Divider()
                actionBar
            }
        }
        .onAppear { model.refresh() }
        .onDisappear { stopRecording() }
        .onChange(of: model.tool) {
            selectedImportIDs = []
            stopRecording()
        }
        .onChange(of: model.importCandidates) { _, candidates in
            selectedImportIDs.formIntersection(Set(candidates.map(\.id)))
        }
        .sheet(isPresented: $showDiff) { diffSheet }
        .confirmationDialog(
            state.t("config.discard"),
            isPresented: Binding(
                get: { pendingURL != nil },
                set: { if !$0 { pendingURL = nil } }
            )
        ) {
            Button(state.t("config.discard"), role: .destructive) {
                if let pendingURL { model.select(url: pendingURL) }
                pendingURL = nil
            }
            Button(state.t("cancel"), role: .cancel) { pendingURL = nil }
        } message: {
            Text(state.t("config.discardMessage"))
        }
        .confirmationDialog(
            state.t("config.rollback"),
            isPresented: $showRollbackConfirm
        ) {
            Button(state.t("config.rollback"), role: .destructive) {
                model.rollback()
            }
            Button(state.t("cancel"), role: .cancel) {}
        } message: {
            Text(state.t("config.rollbackMessage"))
        }
    }

    private var toolList: some View {
        List {
            ForEach(ConfigTool.allCases) { tool in
                Button {
                    guard tool != model.tool else { return }
                    if model.isDirty {
                        pendingTool = tool
                    } else {
                        model.switchTool(tool)
                    }
                } label: {
                    HStack {
                        Label(tool.displayName, systemImage: "terminal")
                        Spacer()
                        if model.tool == tool {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fontWeight(model.tool == tool ? .semibold : .regular)
                .accessibilityAddTraits(
                    model.tool == tool ? .isSelected : [])
            }
        }
        .listStyle(.sidebar)
        .confirmationDialog(
            state.t("config.discard"),
            isPresented: Binding(
                get: { pendingTool != nil },
                set: { if !$0 { pendingTool = nil } }
            )
        ) {
            Button(state.t("config.discard"), role: .destructive) {
                if let pendingTool { model.switchTool(pendingTool) }
                pendingTool = nil
            }
            Button(state.t("cancel"), role: .cancel) { pendingTool = nil }
        } message: {
            Text(state.t("config.discardMessage"))
        }
    }

    private var importSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(state.t("config.importTitle"))
                    .font(.headline)
                Spacer()
                Button(state.t("config.selectAll")) {
                    selectedImportIDs = Set(model.importCandidates.map(\.id))
                }
                .controlSize(.small)
                Button(state.t("config.selectNone")) {
                    selectedImportIDs = []
                }
                .controlSize(.small)
                Button(state.t("config.importButton")) {
                    let selected = model.importCandidates.filter {
                        selectedImportIDs.contains($0.id)
                    }
                    model.importSelected(selected)
                    selectedImportIDs = []
                }
                .disabled(selectedImportIDs.isEmpty)
                .controlSize(.small)
            }
            Text(state.t("config.importNote"))
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.importCandidates) { candidate in
                        Toggle(isOn: Binding(
                            get: { selectedImportIDs.contains(candidate.id) },
                            set: { isOn in
                                if isOn { selectedImportIDs.insert(candidate.id) }
                                else { selectedImportIDs.remove(candidate.id) }
                            }
                        )) {
                            HStack(spacing: 6) {
                                Text(candidate.field)
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(candidate.value)
                                    .font(.system(.body, design: .monospaced))
                                    .lineLimit(1)
                                Text(candidate.sourceName)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
        }
        .padding(12)
    }

    private var fileHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(state.t("config.file"))
                    .font(.caption).foregroundStyle(.secondary)
                if model.existingURLs.count > 1, let selected = model.selectedURL {
                    Picker("", selection: Binding(
                        get: { selected },
                        set: { url in
                            if model.isDirty { pendingURL = url }
                            else { model.select(url: url) }
                        }
                    )) {
                        ForEach(model.existingURLs, id: \.self) { url in
                            Text(displayPath(url)).tag(url)
                        }
                    }
                    .labelsHidden()
                } else if let selected = model.selectedURL {
                    Text(displayPath(selected))
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if model.loaded?.exists == false {
                    Text(state.t("config.willCreate"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if model.existingURLs.count > 1 {
                Text(state.t("config.multipleFiles"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let noteKey = model.tool.noteKey {
                Text(state.t(noteKey))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let extraNoteKey = model.extraNoteKey {
                Text(state.t(extraNoteKey))
                    .font(.caption).foregroundStyle(.orange)
            }
            if model.zshReferenceMissing {
                HStack(spacing: 8) {
                    Text(state.t("config.zshReferenceMissing"))
                        .font(.caption).foregroundStyle(.orange)
                    Button(state.t("config.zshAddReference")) {
                        model.addZshReference()
                    }
                    .controlSize(.small)
                }
            }
            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(12)
    }

    private var form: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(groupedFields, id: \.group) { section in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(section.group)
                                .font(.headline)
                                .padding(.bottom, 8)
                            ForEach(section.fields) { field in
                                fieldRow(field)
                                    .id("\(model.tool.id)-\(field.key)")
                                if field.key != section.fields.last?.key {
                                    Divider()
                                }
                            }
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(model.loaded == nil)
            .onAppear { scrollProxy = proxy }
        }
    }

    /// Popover selection makes the grouped Form jump to the top;
    /// scroll back to the field being edited.
    private func restoreScroll(to fieldKey: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            withAnimation {
                scrollProxy?.scrollTo("\(model.tool.id)-\(fieldKey)", anchor: .center)
            }
        }
    }

    private var groupedFields: [(group: String, fields: [ConfigFieldDefinition])] {
        var order: [String] = []
        var grouped: [String: [ConfigFieldDefinition]] = [:]
        for field in model.tool.fields {
            let group = field.group(chinese: chinese)
            if grouped[group] == nil { order.append(group) }
            grouped[group, default: []].append(field)
        }
        return order.map { ($0, grouped[$0] ?? []) }
    }

    @ViewBuilder
    private func fieldRow(_ field: ConfigFieldDefinition) -> some View {
        let fieldState = model.fieldStates[field.key]
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(field.label(chinese: chinese))
                Text(field.help(chinese: chinese))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(statusText(field: field, state: fieldState))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .frame(width: 200, alignment: .leading)
            Spacer(minLength: 12)
            control(field: field, state: fieldState)
                .frame(width: 320, alignment: .leading)
            Button {
                model.setRaw(nil, forKey: field.key)
            } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .buttonStyle(.borderless)
            .disabled(fieldState?.raw == nil || fieldState?.isReadOnly == true)
            .help(state.t("config.resetDefault"))
            .accessibilityLabel(state.t("config.resetDefault"))
            .frame(width: 24)
        }
        .padding(.vertical, 2)
        .disabled(fieldState?.isReadOnly == true)
    }

    private func statusText(
        field: ConfigFieldDefinition,
        state fieldState: ConfigToolViewModel.FieldState?
    ) -> String {
        guard let fieldState else { return "" }
        if let reason = fieldState.readOnlyReasonKey { return state.t(reason) }
        if fieldState.isDirty { return state.t("config.modified") }
        if fieldState.raw != nil { return state.t("config.explicit") }
        if let fallback = field.defaultRaw {
            return "\(state.t("config.unset")) · \(state.t("config.default")) \(fallback)"
        }
        return state.t("config.unset")
    }

    @ViewBuilder
    private func control(
        field: ConfigFieldDefinition,
        state fieldState: ConfigToolViewModel.FieldState?
    ) -> some View {
        switch field.kind {
        case .toggle(let trueValue, let falseValue):
            Toggle("", isOn: Binding(
                get: { (fieldState?.raw ?? field.defaultRaw) == trueValue },
                set: { model.setRaw($0 ? trueValue : falseValue, forKey: field.key) }
            ))
            .labelsHidden()
            .accessibilityLabel(field.label(chinese: chinese))
            .frame(maxWidth: .infinity, alignment: .leading)
        case .choice(let options):
            let current = fieldState?.raw ?? field.defaultRaw ?? options.first ?? ""
            Picker("", selection: Binding(
                get: { current },
                set: { model.setRaw($0, forKey: field.key) }
            )) {
                if !options.contains(current) {
                    Text(current).tag(current)
                }
                ForEach(options, id: \.self) { option in
                    Text(option).tag(option)
                }
            }
            .labelsHidden()
            .accessibilityLabel(field.label(chinese: chinese))
            .frame(width: 220, alignment: .leading)
        case .number(let range, let step, let isInteger):
            HStack {
                TextField("", text: Binding(
                    get: { fieldState?.raw ?? field.defaultRaw ?? "" },
                    set: { model.setRaw($0.isEmpty ? nil : $0, forKey: field.key) }
                ))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 110)
                Stepper("", value: Binding(
                    get: {
                        Double(fieldState?.raw ?? field.defaultRaw ?? "") ?? range.lowerBound
                    },
                    set: { value in
                        let clamped = min(max(value, range.lowerBound), range.upperBound)
                        model.setRaw(
                            isInteger
                                ? String(Int(clamped.rounded()))
                                : trimNumber(clamped),
                            forKey: field.key)
                    }
                ), in: range, step: step)
                .labelsHidden()
                .accessibilityLabel(field.label(chinese: chinese))
            }
        case .text:
            TextField(
                field.defaultRaw ?? state.t("config.unset"),
                text: Binding(
                    get: { fieldState?.raw ?? "" },
                    set: { model.setRaw($0.isEmpty ? nil : $0, forKey: field.key) }
                ))
                .textFieldStyle(.roundedBorder)
        case .textList:
            textListControl(field: field, state: fieldState)
        case .choiceOrText:
            themeControl(field: field, state: fieldState)
        case .keybindList(let separator, let actions):
            keybindControl(field: field, state: fieldState, separator: separator, actions: actions)
        }
    }

    @ViewBuilder
    private func textListControl(
        field: ConfigFieldDefinition,
        state fieldState: ConfigToolViewModel.FieldState?
    ) -> some View {
        let entries = fieldState?.raw.map {
            $0.split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
        } ?? []
        VStack(alignment: .leading, spacing: 6) {
            ForEach(
                entries.indices.map {
                    (id: rowID(fieldKey: field.key, index: $0, count: entries.count),
                     index: $0)
                },
                id: \.id
            ) { item in
                let index = item.index
                HStack(spacing: 6) {
                    TextField("", text: Binding(
                        get: { index < entries.count ? entries[index] : "" },
                        set: { newValue in
                            var updated = entries
                            guard index < updated.count else { return }
                            updated[index] = newValue
                            let allEmpty = updated.allSatisfy {
                                $0.trimmingCharacters(in: .whitespaces).isEmpty
                            }
                            model.setRaw(
                                allEmpty ? nil : updated.joined(separator: "\n"),
                                forKey: field.key)
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    Button {
                        var updated = entries
                        guard index < updated.count else { return }
                        updated.remove(at: index)
                        model.setRaw(
                            updated.isEmpty ? nil : updated.joined(separator: "\n"),
                            forKey: field.key)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(state.t("config.removeItem"))
                }
            }
            Button {
                let updated = entries + [""]
                model.setRaw(updated.joined(separator: "\n"), forKey: field.key)
            } label: {
                Label(state.t("config.addItem"), systemImage: "plus")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder
    private func keybindControl(
        field: ConfigFieldDefinition,
        state fieldState: ConfigToolViewModel.FieldState?,
        separator: String,
        actions: [KeybindAction]
    ) -> some View {
        let entries = fieldState?.raw.map {
            $0.split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
        } ?? []
        VStack(alignment: .leading, spacing: 6) {
            ForEach(
                entries.indices.map {
                    (id: rowID(fieldKey: field.key, index: $0, count: entries.count),
                     index: $0)
                },
                id: \.id
            ) { item in
                let index = item.index
                let parts = entries[index].split(
                    separator: Character(separator), maxSplits: 1,
                    omittingEmptySubsequences: false).map(String.init)
                HStack(spacing: 6) {
                    TextField(state.t("config.keybindKeys"), text: Binding(
                        get: { parts.first ?? "" },
                        set: { newKeys in
                            updateKeybind(
                                entries: entries, index: index,
                                keys: newKeys,
                                action: parts.count > 1 ? parts[1] : "",
                                separator: separator, field: field)
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    Button {
                        toggleRecording(
                            row: index, entries: entries,
                            action: parts.count > 1 ? parts[1] : "",
                            separator: separator, field: field)
                    } label: {
                        if recordingRow == index {
                            Text(state.t("config.pressKeys"))
                                .font(.caption)
                        } else {
                            Image(systemName: "keyboard")
                        }
                    }
                    .accessibilityLabel(state.t("config.recordKeys"))
                    TextField(state.t("config.keybindAction"), text: Binding(
                        get: { parts.count > 1 ? parts[1] : "" },
                        set: { newAction in
                            updateKeybind(
                                entries: entries, index: index,
                                keys: parts.first ?? "",
                                action: newAction,
                                separator: separator, field: field)
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    ThemePickerButton(
                        options: actions.map(\.name),
                        details: Dictionary(uniqueKeysWithValues: actions.map {
                            ($0.name, chinese ? $0.detailZh : $0.detailEn)
                        }),
                        current: parts.count > 1 ? parts[1] : "",
                        searchPlaceholder: state.t("config.searchOptions"),
                        accessibilityLabel: state.t("config.chooseOption")
                    ) { picked in
                        updateKeybind(
                            entries: entries, index: index,
                            keys: parts.first ?? "",
                            action: picked,
                            separator: separator, field: field)
                        restoreScroll(to: field.key)
                    }
                    Button {
                        var updated = entries
                        guard index < updated.count else { return }
                        updated.remove(at: index)
                        model.setRaw(
                            updated.isEmpty ? nil : updated.joined(separator: "\n"),
                            forKey: field.key)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(state.t("config.removeItem"))
                }
            }
            Button {
                let updated = entries + [separator]
                model.setRaw(updated.joined(separator: "\n"), forKey: field.key)
            } label: {
                Label(state.t("config.addItem"), systemImage: "plus")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
    }

    private func toggleRecording(
        row: Int, entries: [String], action: String,
        separator: String, field: ConfigFieldDefinition
    ) {
        if recordingRow == row {
            stopRecording()
            return
        }
        stopRecording()
        recordingRow = row
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if let formatted = KeybindFormat.format(
                modifierFlagsRawValue: event.modifierFlags.rawValue,
                keyCode: event.keyCode,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers) {
                let currentEntries = (model.fieldStates[field.key]?.raw ?? "")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map(String.init)
                let currentAction = currentEntries.indices.contains(row)
                    ? currentEntries[row].split(
                        separator: Character(separator), maxSplits: 1,
                        omittingEmptySubsequences: false)
                        .dropFirst().first.map(String.init) ?? action
                    : action
                updateKeybind(
                    entries: currentEntries, index: row, keys: formatted,
                    action: currentAction, separator: separator, field: field)
                restoreScroll(to: field.key)
            }
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        recordingRow = nil
    }

    private func updateKeybind(
        entries: [String], index: Int, keys: String, action: String,
        separator: String, field: ConfigFieldDefinition
    ) {
        var updated = entries
        guard index < updated.count else { return }
        updated[index] = keys + separator + action
        let allEmpty = updated.allSatisfy {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: separator + " \t"))
                .isEmpty
        }
        model.setRaw(
            allEmpty ? nil : updated.joined(separator: "\n"),
            forKey: field.key)
    }

    @ViewBuilder
    private func themeControl(
        field: ConfigFieldDefinition,
        state fieldState: ConfigToolViewModel.FieldState?
    ) -> some View {
        HStack(spacing: 6) {
            TextField(
                state.t("config.unset"),
                text: Binding(
                    get: { fieldState?.raw ?? "" },
                    set: { model.setRaw($0.isEmpty ? nil : $0, forKey: field.key) }
                ))
                .textFieldStyle(.roundedBorder)
            ThemePickerButton(
                options: model.options(for: field),
                current: fieldState?.raw ?? "",
                searchPlaceholder: state.t("config.searchOptions"),
                accessibilityLabel: state.t("config.chooseOption")
            ) { picked in
                model.setRaw(picked, forKey: field.key)
            }
        }
    }

    private func trimNumber(_ value: Double) -> String {
        var text = String(format: "%.2f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    private var actionBar: some View {
        HStack {
            if let applyingError = model.applyingError {
                Text(applyingError)
                    .font(.caption).foregroundStyle(.red)
                    .lineLimit(2)
            } else if let statusKey = model.statusKey {
                Text(state.t(statusKey))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button(state.t("config.openFile")) { model.openOriginalFile() }
                .disabled(model.loaded?.exists != true)
            Button(state.t("config.rollback")) { showRollbackConfirm = true }
                .disabled(!model.hasBackup || model.isDirty)
            Button(state.t("config.discard")) { model.discard() }
                .disabled(!model.isDirty)
            Button(state.t("config.viewDiff")) { showDiff = true }
                .disabled(!model.isDirty)
            Button(state.t("config.save")) { model.save() }
                .disabled(!model.isDirty || model.loaded == nil
                    || model.applyingError != nil)
                .keyboardShortcut("s", modifiers: .command)
        }
        .padding(12)
    }

    private var diffSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(state.t("config.viewDiff")).font(.headline)
            ScrollView {
                Text(model.applyingError ?? model.diffLines.joined(separator: "\n"))
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button(state.t("ok")) { showDiff = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 520, minHeight: 320)
    }

    private func displayPath(_ url: URL) -> String {
        let homePath = state.home.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path.hasPrefix(homePath + "/") {
            return "~/" + String(path.dropFirst(homePath.count + 1))
        }
        return path
    }
}

/// Searchable theme list popover; the adjacent text field stays editable
/// for custom theme names.
private struct ThemePickerButton: View {
    let options: [String]
    var details: [String: String] = [:]
    let current: String
    let searchPlaceholder: String
    let accessibilityLabel: String
    let onPick: (String) -> Void

    @State private var isPresented = false
    @State private var query = ""

    private var filtered: [String] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return options }
        return options.filter {
            $0.localizedCaseInsensitiveContains(trimmed)
                || (details[$0]?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
    }

    var body: some View {
        Button {
            query = ""
            isPresented = true
        } label: {
            Image(systemName: "chevron.up.chevron.down")
        }
        .accessibilityLabel(accessibilityLabel)
        .popover(isPresented: $isPresented) {
            VStack(spacing: 8) {
                TextField(searchPlaceholder, text: $query)
                    .textFieldStyle(.roundedBorder)
                List(filtered, id: \.self) { option in
                    Button {
                        onPick(option)
                        isPresented = false
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option)
                                if let detail = details[option] {
                                    Text(detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if option == current {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
            }
            .padding(12)
            .frame(width: 320, height: 380)
        }
    }
}
