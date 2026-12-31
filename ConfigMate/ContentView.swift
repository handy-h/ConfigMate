import SwiftUI

struct ContentView: View {
    @ObservedObject var state: AppState
    @State private var tab = 0
    @State private var searchText = ""
    @State private var showRimeStaleConfirm = false
    @State private var showRestoreConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if tab == 0 {
                backupView
            } else {
                restoreView
            }
        }
        .frame(minWidth: 720, minHeight: 520)
        .onAppear {
            if !state.hasScanned { state.scan() }
        }
        .alert(state.alertTitle ?? "", isPresented: Binding(
            get: { state.alertTitle != nil },
            set: { if !$0 { state.alertTitle = nil; state.alertMessage = nil } }
        )) {
            Button(state.t("ok")) {}
        } message: {
            Text(state.alertMessage ?? "")
        }
        .confirmationDialog(state.t("rimeStaleTitle"), isPresented: $showRimeStaleConfirm) {
            Button(state.t("continueAnyway")) { state.performBackup() }
            Button(state.t("cancel"), role: .cancel) {}
        } message: {
            Text(state.t("rimeStaleMessage"))
        }
        .confirmationDialog(state.t("confirmRestoreTitle"), isPresented: $showRestoreConfirm) {
            Button(state.t("startRestore")) { state.performRestore() }
            Button(state.t("cancel"), role: .cancel) {}
        } message: {
            Text(state.t("confirmRestoreMessage"))
        }
    }

    private var header: some View {
        HStack {
            Picker("", selection: $tab) {
                Text(state.t("tab.backup")).tag(0)
                Text(state.t("tab.restore")).tag(1)
            }
            .pickerStyle(.segmented)
            .frame(width: 220)
            Spacer()
            if state.isBusy {
                ProgressView().controlSize(.small)
            }
            Menu {
                Picker(state.t("language"), selection: $state.language) {
                    Text(state.t("language.auto")).tag(LanguagePreference.auto)
                    Text(state.t("language.zh")).tag(LanguagePreference.zhHans)
                    Text(state.t("language.en")).tag(LanguagePreference.en)
                }
            } label: {
                Image(systemName: "globe")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 44)
        }
        .padding(12)
    }

    // MARK: Backup tab

    private var backupView: some View {
        VStack(spacing: 0) {
            HStack {
                Button(state.t("rescan")) { state.scan() }
                Button(state.t("selectAll")) {
                    state.selectedIDs = Set(state.items.filter(\.isSelectable).map(\.id))
                }
                Button(state.t("selectNone")) { state.selectedIDs = [] }
                TextField(state.t("searchPlaceholder"), text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 280)
                Spacer()
                Button(state.t("addCustom")) { state.addCustomItem() }
            }
            .padding(12)
            .disabled(state.isBusy)

            if state.items.isEmpty {
                Spacer()
                Text(state.isBusy ? state.t("scanning") : state.t("noItems"))
                    .foregroundStyle(.secondary)
                Spacer()
            } else if filteredItems.isEmpty {
                Spacer()
                Text(state.t("noSearchResults"))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                List {
                    ForEach(Catalog.categoryOrder, id: \.self) { category in
                        let group = filteredItems.filter { $0.categoryKey == category }
                        if !group.isEmpty {
                            Section(state.t(category)) {
                                ForEach(group) { item in
                                    itemRow(item)
                                }
                            }
                        }
                    }
                }
            }

            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.t("destination")).font(.caption).foregroundStyle(.secondary)
                    Text(state.destinationURL?.path ?? state.t("notChosen"))
                        .lineLimit(1).truncationMode(.middle)
                }
                Button(state.t("choose")) { state.chooseDestination() }
                Spacer()
                Text("\(state.t("selectedSummary")) \(state.selectedItems.count) · \(formatSize(state.selectedItems.reduce(0) { $0 + $1.totalSize }))")
                    .foregroundStyle(.secondary)
                Button(state.t("startBackup")) {
                    if state.selectedRimeStale {
                        showRimeStaleConfirm = true
                    } else {
                        state.performBackup()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(state.isBusy || state.destinationURL == nil || state.selectedItems.isEmpty)
            }
            .padding(12)
        }
    }

    /// Backup list filtered by the search field (name or path, case-insensitive).
    private var filteredItems: [ScannedItem] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return state.items }
        return state.items.filter { item in
            item.name.localizedCaseInsensitiveContains(query)
                || item.id.localizedCaseInsensitiveContains(query)
                || item.displayPaths.contains {
                    $0.localizedCaseInsensitiveContains(query)
                }
        }
    }

    private func itemRow(_ item: ScannedItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { state.selectedIDs.contains(item.id) },
                set: { on in
                    if on { state.selectedIDs.insert(item.id) }
                    else { state.selectedIDs.remove(item.id) }
                }))
                .labelsHidden()
                .disabled(!item.isSelectable)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(item.name).fontWeight(.medium)
                    changeBadge(item)
                    if item.isEmpty {
                        badge(state.t("emptyDir"), color: .gray)
                    }
                    if item.unavailableReasonKey != nil {
                        badge(state.t("unavailable"), color: .red)
                    }
                    if item.files.contains(where: \.redacted) {
                        badge(state.t("redactedBadge"), color: .purple)
                    }
                    if item.kind == .custom {
                        Button(state.t("removeCustom")) {
                            state.removeCustomItem(id: item.id)
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
                Text(item.displayPaths.joined(separator: "  "))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                if let reason = item.unavailableReasonKey {
                    Text(state.t(reason)).font(.caption).foregroundStyle(.red)
                }
                if item.rimeSnapshotStale {
                    Label(state.t("rimeStale"), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                if !item.files.isEmpty || !item.directories.isEmpty {
                    Text("\(item.files.count) \(state.t("filesCount")) · \(item.directories.count) \(state.t("directoriesCount")) · \(formatSize(item.totalSize))\(modifiedText(item))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !item.files.isEmpty {
                    DisclosureGroup {
                        ForEach(item.files) { file in
                            HStack {
                                Text(file.archiveRelativePath)
                                    .font(.caption.monospaced())
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(formatSize(file.size))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } label: {
                        Text(state.t("filesCount")).font(.caption)
                    }
                }
            }
            Spacer()
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func changeBadge(_ item: ScannedItem) -> some View {
        switch item.changeStatus {
        case .changed: badge(state.t("changed"), color: .orange)
        case .unchanged: badge(state.t("unchanged"), color: .green)
        case .neverBackedUp: badge(state.t("neverBackedUp"), color: .blue)
        case .unknown: EmptyView()
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private func modifiedText(_ item: ScannedItem) -> String {
        guard let date = item.latestModified else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L10n.isChinese(state.language) ? "zh_Hans" : "en_US")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return " · \(state.t("modified")) \(formatter.string(from: date))"
    }

    // MARK: Restore tab

    private var restoreView: some View {
        VStack(spacing: 0) {
            HStack {
                Button(state.t("chooseZip")) { state.chooseRestoreZip() }
                Text(state.restoreSession?.zipURL.lastPathComponent ?? state.t("noZipChosen"))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
            }
            .padding(12)
            .disabled(state.isBusy)

            if let session = state.restoreSession {
                HStack(spacing: 16) {
                    Text("\(state.t("fromMachine")): \(session.manifest.machineName)")
                    Text("\(state.t("createdAt")): \(session.manifest.createdAt)")
                    Spacer()
                }
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 12)

                if session.manifest.hasEnvironmentReport {
                    Label(state.t("envReportNote"), systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                }

                List(session.manifest.items) { item in
                    HStack(alignment: .top, spacing: 10) {
                        Toggle("", isOn: Binding(
                            get: { state.restoreSelectedIDs.contains(item.id) },
                            set: { on in
                                if on { state.restoreSelectedIDs.insert(item.id) }
                                else { state.restoreSelectedIDs.remove(item.id) }
                            }))
                            .labelsHidden()
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).fontWeight(.medium)
                            Text(item.originalPaths.joined(separator: "  "))
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                            Text("\(item.files.count) \(state.t("filesCount")) · \(formatSize(item.totalSize))")
                                .font(.caption).foregroundStyle(.secondary)
                            if !item.redactedFiles.isEmpty {
                                Label(state.t("redactedBadge"),
                                      systemImage: "eye.slash")
                                    .font(.caption).foregroundStyle(.purple)
                            }
                        }
                        Spacer()
                    }
                }
            } else {
                Spacer()
                Text(state.t("noZipChosen")).foregroundStyle(.secondary)
                Spacer()
            }

            Divider()
            HStack {
                Spacer()
                Button(state.t("startRestore")) { showRestoreConfirm = true }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.isBusy || state.restoreSession == nil
                              || state.restoreSelectedIDs.isEmpty)
            }
            .padding(12)
        }
    }

    private func formatSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

struct SettingsView: View {
    @ObservedObject var state: AppState

    var body: some View {
        Form {
            Picker(state.t("language"), selection: $state.language) {
                Text(state.t("language.auto")).tag(LanguagePreference.auto)
                Text(state.t("language.zh")).tag(LanguagePreference.zhHans)
                Text(state.t("language.en")).tag(LanguagePreference.en)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
