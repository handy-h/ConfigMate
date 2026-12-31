import SwiftUI

struct ContentView: View {
    @ObservedObject var state: AppState
    @State private var tab = 0
    @State private var searchText = ""
    @State private var showRimeStaleConfirm = false
    @State private var showRestoreConfirm = false
    @State private var restoreConfirmationSessionID: UUID?

    private struct ItemGroup: Identifiable {
        let id: String
        let items: [ScannedItem]
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if state.isBusy { operationBar }
            Divider()
            // Keep all tabs alive so unsaved config edits survive
            // switching to backup/restore and back.
            ZStack {
                backupView
                    .opacity(tab == 0 ? 1 : 0)
                    .allowsHitTesting(tab == 0)
                restoreView
                    .opacity(tab == 1 ? 1 : 0)
                    .allowsHitTesting(tab == 1)
                ToolConfigView(state: state)
                    .opacity(tab == 2 ? 1 : 0)
                    .allowsHitTesting(tab == 2)
            }
        }
        .frame(minWidth: 840, minHeight: 520)
        .onAppear {
            if !state.hasScanned && !state.isBusy { state.scan() }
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
            if let sessionID = restoreConfirmationSessionID {
                Button(state.t("startRestore"), role: .destructive) {
                    state.performRestore(sessionID: sessionID)
                    restoreConfirmationSessionID = nil
                }
            }
            Button(state.t("cancel"), role: .cancel) {
                restoreConfirmationSessionID = nil
            }
        } message: {
            if let sessionID = restoreConfirmationSessionID {
                Text(state.restoreConfirmationMessage(sessionID: sessionID))
            }
        }
        .onChange(of: showRestoreConfirm) { _, showing in
            if !showing { restoreConfirmationSessionID = nil }
        }
        .onChange(of: state.restoreSessionID) { _, newID in
            if showRestoreConfirm, newID != restoreConfirmationSessionID {
                showRestoreConfirm = false
                restoreConfirmationSessionID = nil
            }
        }
    }

    private var header: some View {
        HStack {
            Picker("", selection: $tab) {
                Text(state.t("tab.backup")).tag(0)
                Text(state.t("tab.restore")).tag(1)
                Text(state.t("tab.configure")).tag(2)
            }
            .pickerStyle(.segmented)
            .frame(width: 300)
            .accessibilityLabel(state.t("tab.backup") + " / " + state.t("tab.restore")
                                + " / " + state.t("tab.configure"))
            Spacer()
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
            .accessibilityLabel(state.t("language"))
        }
        .padding(12)
    }

    private var operationBar: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(state.operationPhaseKey.map { state.t($0) } ?? state.t("operationInProgress"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            Button(state.t("cancelOperation")) { state.cancelCurrentOperation() }
                .disabled(state.isCancelling)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.35))
        .accessibilityElement(children: .contain)
    }

    // MARK: Backup tab

    private var backupView: some View {
        let groups = filteredGroups
        return VStack(spacing: 0) {
            HStack {
                Button(state.t("rescan")) { state.scan() }
                Button(state.t("selectAll")) {
                    let visible = Set(filteredItems.filter(\.isSelectable).map(\.id))
                    state.selectedIDs.formUnion(visible)
                }
                Button(state.t("selectNone")) {
                    if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        state.selectedIDs = []
                    } else {
                        state.selectedIDs.subtract(Set(filteredItems.map(\.id)))
                    }
                }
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
            } else if groups.isEmpty {
                Spacer()
                Text(state.t("noSearchResults"))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(groups) { group in
                            Section {
                                ForEach(group.items) { item in
                                    itemRow(item)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 5)
                                    Divider().padding(.leading, 42)
                                }
                            } header: {
                                Text(state.t(group.id))
                                    .font(.headline)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.background)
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
                    .disabled(state.isBusy)
                Spacer()
                Text("\(state.t("selectedSummary")) \(state.selectedItems.count) · \(state.formatSize(state.selectedTotalSize))")
                    .foregroundStyle(.secondary)
                Button(state.t("startBackup")) {
                    if state.selectedRimeStale {
                        showRimeStaleConfirm = true
                    } else {
                        state.performBackup()
                    }
                }
                .disabled(state.isBusy || !state.snapshotIsValid || state.destinationURL == nil
                          || state.selectedItems.isEmpty)
            }
            .padding(12)
        }
    }

    /// Filter and group once per view update, including localized names.
    private var filteredGroups: [ItemGroup] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [ScannedItem]
        if query.isEmpty {
            filtered = state.items
        } else {
            filtered = state.items.filter { item in
                item.name.localizedCaseInsensitiveContains(query)
                    || state.itemName(item).localizedCaseInsensitiveContains(query)
                    || item.id.localizedCaseInsensitiveContains(query)
                    || item.displayPaths.contains {
                        $0.localizedCaseInsensitiveContains(query)
                    }
            }
        }
        let grouped = Dictionary(grouping: filtered, by: \.categoryKey)
        var categories = Catalog.categoryOrder
        let extra = grouped.keys.filter { !categories.contains($0) }.sorted()
        categories.append(contentsOf: extra)
        return categories.compactMap { category in
            guard let items = grouped[category], !items.isEmpty else { return nil }
            return ItemGroup(id: category, items: items)
        }
    }

    private var filteredItems: [ScannedItem] {
        filteredGroups.flatMap(\.items)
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
                .disabled(state.isBusy || !item.isSelectable)
                .accessibilityLabel(
                    "\(state.t("accessibility.backupToggle")): \(state.itemName(item))")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(state.itemName(item)).fontWeight(.medium)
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
                    if state.isLarge(item) {
                        badge(state.t("largeItem"), color: .orange)
                    }
                    if item.kind == .custom {
                        Button(state.t("removeCustom")) {
                            state.removeCustomItem(id: item.id)
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        .disabled(state.isBusy)
                    }
                }
                Text(item.displayPaths.joined(separator: "  "))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                if let reason = item.unavailableReasonKey {
                    Text(state.localizedIssue(reason)).font(.caption).foregroundStyle(.red)
                }
                if item.rimeSnapshotStale {
                    Label(state.t("rimeStale"), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                ForEach(item.issues, id: \.self) { issue in
                    Label(state.localizedIssue(issue), systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !item.files.isEmpty || !item.directories.isEmpty {
                    Text("\(item.files.count) \(state.t("filesCount")) · \(item.directories.count) \(state.t("directoriesCount")) · \(state.formatSize(item.totalSize))\(modifiedText(item))")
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
                                Text(state.formatSize(file.size))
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
        return " · \(state.t("modified")) \(state.formatDate(date))"
    }

    // MARK: Restore tab

    private var restoreView: some View {
        VStack(spacing: 0) {
            HStack {
                Button(state.t("chooseZip")) { state.chooseRestoreZip() }
                if state.restoreSession != nil {
                    Button(state.t("clearRestore")) { state.discardRestoreSession() }
                }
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
                    Text("\(state.t("createdAt")): \(state.formatTimestamp(session.manifest.createdAt))")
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

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(session.manifest.items) { item in
                            restoreItemRow(item)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                            Divider().padding(.leading, 42)
                        }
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
                Button(state.t("startRestore")) {
                    restoreConfirmationSessionID = state.restoreSessionID
                    showRestoreConfirm = restoreConfirmationSessionID != nil
                }
                .disabled(state.isBusy || state.restoreSessionID == nil
                          || state.restoreSelectedIDs.isEmpty)
            }
            .padding(12)
        }
    }

    private func restoreItemRow(_ item: ManifestItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { state.restoreSelectedIDs.contains(item.id) },
                set: { on in
                    if on { state.restoreSelectedIDs.insert(item.id) }
                    else { state.restoreSelectedIDs.remove(item.id) }
                }))
                .labelsHidden()
                .disabled(state.isBusy)
                .accessibilityLabel(
                    "\(state.t("accessibility.restoreToggle")): \(state.itemName(item))")
            VStack(alignment: .leading, spacing: 3) {
                Text(state.itemName(item)).fontWeight(.medium)
                Text(item.originalPaths.joined(separator: "  "))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Text("\(item.files.count) \(state.t("filesCount")) · \(item.directories.count) \(state.t("directoriesCount")) · \(state.formatSize(item.totalSize))")
                    .font(.caption).foregroundStyle(.secondary)
                if !item.redactedFiles.isEmpty {
                    Label(state.t("redactedBadge"), systemImage: "eye.slash")
                        .font(.caption).foregroundStyle(.purple)
                }
            }
            Spacer()
        }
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
            .accessibilityLabel(state.t("language"))
        }
        .padding(20)
        .frame(width: 360)
    }
}
