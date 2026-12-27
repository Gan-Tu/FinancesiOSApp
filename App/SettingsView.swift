import CryptoKit
import ZIPFoundation
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: MobileLedgerStore
    @Binding var route: EditorRoute?
    @State private var confirmingJournalDelete: Ledger?
    @State private var confirmingCurrencyDelete: Commodity?
    @State private var editorRoute: EditorRoute?
    @AppStorage(JournalVisibility.preferenceKey, store: MobileDisplayPreferences.defaults) private var hiddenJournalIDs = ""
    private var visibility: JournalVisibility { JournalVisibility(rawValue: hiddenJournalIDs) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { SystemIntegrationsSettingsView() } label: {
                        SettingsIconLabel(title: "Quick Entry & Shortcuts", systemImage: "bolt.fill", tint: .orange)
                    }
                    NavigationLink { SuggestionsSettingsView() } label: {
                        SettingsIconLabel(title: "Suggestions", systemImage: "tray", tint: .blue)
                    }
                }
                Section {
                    NavigationLink {
                        CloudSyncManagementView()
                    } label: {
                        SettingsIconLabel(title: "iCloud Sync", systemImage: "icloud.fill", tint: .blue)
                    }
                    NavigationLink {
                        SecuritySettingsView()
                    } label: {
                        SettingsIconLabel(title: "Security", systemImage: "lock.fill", tint: .red)
                    }
                }

                Section {
                    NavigationLink {
                        BackupSettingsView()
                    } label: {
                        SettingsIconLabel(title: "Backup", systemImage: "externaldrive.fill", tint: .green)
                    }
                }

                Section {
                    NavigationLink {
                        FinancesForMacView()
                    } label: {
                        SettingsIconLabel(title: "Finances for Mac", systemImage: "macbook", tint: .green)
                    }
                    NavigationLink {
                        HelpSettingsView()
                    } label: {
                        SettingsIconLabel(title: "Help", systemImage: "questionmark.square.fill", tint: .purple)
                    }
                }

                Section {
                    NavigationLink { AssistantPreferencesView() } label: {
                        SettingsIconLabel(title: "Ask AI", systemImage: "message.badge.waveform", tint: .green)
                    }
                    NavigationLink {
                        ScrollView { ReceiptAISettingsView(accounts: store.data.accounts).padding() }
                            .navigationTitle("Receipt Suggestions")
                    } label: { SettingsIconLabel(title: "Receipt Suggestions", systemImage: "sparkles", tint: .purple) }
                }
                Section {
                    NavigationLink {
                        DisplaySettingsView()
                    } label: {
                        SettingsIconLabel(title: "Display", systemImage: "textformat.size", tint: .green)
                    }
                }

                Section {
                    ForEach(visibility.visible(in: store.orderedLedgers)) { ledger in
                        HStack {
                            Button {
                                store.selectLedger(ledger.id)
                            } label: {
                                Label(ledger.name, systemImage: ledger.id == store.selectedLedgerID ? "checkmark.circle.fill" : "folder")
                            }
                            .buttonStyle(.plain)
                            Spacer()
                            Menu {
                                Button {
                                    editorRoute = .journalRename(ledger)
                                } label: {
                                    Label("Rename", systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    confirmingJournalDelete = ledger
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("Actions for journal \(ledger.name)")
                        }
                    }
                    NavigationLink {
                        HiddenJournalsView()
                    } label: {
                        Label("Hidden Journals", systemImage: "archivebox")
                    }
                    Button {
                        editorRoute = .journalNew
                    } label: {
                        Label("New Journal", systemImage: "plus")
                    }
                } header: {
                    Text("Journals")
                }
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .environment(\.defaultMinListRowHeight, 44)

                Section {
                    ForEach(store.selectedLedgerCurrencies) { currency in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(currency.symbol)
                                    .font(.body.weight(.semibold))
                                Text(currency.name)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Menu {
                                Button {
                                    editorRoute = .currency(store.draft(for: currency))
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    confirmingCurrencyDelete = currency
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("Actions for currency \(currency.symbol)")
                        }
                        .padding(.vertical, 8)
                    }
                    Button {
                        editorRoute = .currency(store.draft(for: nil))
                    } label: {
                        Label("New Currency", systemImage: "plus")
                    }
                } header: {
                    Text("Currencies")
                }
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .environment(\.defaultMinListRowHeight, 44)

                Section {
                    ForEach(store.selectedLedgerTransactionTemplates) { template in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(template.name)
                                    .font(.body.weight(.medium))
                                let subtitle = template.payee.isEmpty ? template.note : template.payee
                                if !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.vertical, 4)
                            Spacer()
                            Menu {
                                Button {
                                    editorRoute = .template(store.templateDraft(for: template))
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("Actions for template \(template.name)")
                        }
                    }
                    Button {
                        editorRoute = .template(store.templateDraft(for: nil))
                    } label: {
                        Label("New Template", systemImage: "plus")
                    }
                } header: {
                    Text("Templates")
                }
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .environment(\.defaultMinListRowHeight, 44)
            }
            .navigationTitle("Settings")
            .listStyle(.insetGrouped).compactGroupedForm()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .sheet(item: $editorRoute) { route in
            EditorSheet(route: route)
        }
        .confirmationDialog("Delete Journal?", isPresented: Binding(
            get: { confirmingJournalDelete != nil },
            set: { if !$0 { confirmingJournalDelete = nil } }
        ), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let ledger = confirmingJournalDelete {
                    store.deleteJournal(ledger.id)
                }
                confirmingJournalDelete = nil
            }
        }
        .confirmationDialog("Delete Currency?", isPresented: Binding(
            get: { confirmingCurrencyDelete != nil },
            set: { if !$0 { confirmingCurrencyDelete = nil } }
        ), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let currency = confirmingCurrencyDelete {
                    store.deleteCurrency(currency.id)
                }
                confirmingCurrencyDelete = nil
            }
        }

    }
}

struct SettingsIconLabel: View {
    var title: String
    var systemImage: String
    var tint: Color

    var body: some View {
        Label {
            Text(title)
                .foregroundStyle(.primary)
        } icon: {
            Image(systemName: systemImage)
                .resizable().scaledToFit()
                .frame(width: 16, height: 16)
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(tint, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
    }
}

struct CloudSyncManagementView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @EnvironmentObject private var syncState: MobileCloudSyncState
    @State private var showingConnection = false
    @State private var showingConflicts = false
    @State private var confirmingReset = false
    @State private var isRetryingPersistence = false

    var body: some View {
        FinanceForm {
            FinanceFormCard {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: Binding(get: { store.data.syncEnabled }, set: { store.setSyncEnabled($0) })) {
                        Text("Cloud Sync").font(.title)
                    }
                    .tint(.green)
                    .accessibilityIdentifier("cloud-sync-toggle")
                    Text("Keep your data up-to-date between your iPhone, iPad and Mac. Data is securely stored on iCloud.")
                        .font(.body).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
            }

            if let error = store.localPersistenceError {
                FinanceFormCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Changes Not Saved", systemImage: "exclamationmark.triangle")
                            .font(.headline).foregroundStyle(.red)
                        Text(error.message).font(.footnote).foregroundStyle(Color(uiColor: .secondaryLabel))
                        Button(isRetryingPersistence ? "Retrying Save…" : "Retry Saving Changes", action: retryLocalSave)
                            .disabled(isRetryingPersistence)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("STATUS").font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 20)
                FinanceFormCard {
                    FinanceFormRow(last: true) {
                        if store.cloudSyncConflicts.isEmpty {
                            if syncState.progress.isRunning {
                                CloudSyncRunningStatus(progress: syncState.progress)
                            } else {
                                Text(cloudSyncStatusText).foregroundStyle(.primary)
                            }
                        } else {
                            Button { showingConflicts = true } label: {
                                FinanceFormLabel(title: "Changes Need Review", value: "\(store.cloudSyncConflicts.count)")
                            }.buttonStyle(.plain)
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("cloud-sync-status")
            }

            FinanceFormCard {
                FinanceFormRow {
                    Button("Synchronize Now") { store.synchronizeNow() }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        .disabled(!store.data.syncEnabled || syncState.progress.isRunning)
                }
                FinanceFormRow(last: true) {
                    Button("Reset...", role: .destructive) { confirmingReset = true }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        .disabled(!canResetCloudSync)
                }
            }
        }
        .navigationTitle("Cloud Sync")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color(uiColor: .systemBackground), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingConnection = true } label: {
                    Image(systemName: "questionmark.circle").font(.title2)
                }.accessibilityLabel("Cloud Sync Help")
            }
        }
        .sheet(isPresented: $showingConnection) { CloudSyncSettingsView() }
        .sheet(isPresented: $showingConflicts) {
            NavigationStack {
                List { MobileCloudSyncConflictsSection() }
                    .navigationTitle("Review Changes").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingConflicts = false } } }
            }
        }
        .confirmationDialog("Reset Cloud Sync?", isPresented: $confirmingReset, titleVisibility: .visible) {
            Button("Reset Local Sync State", role: .destructive) { Task { await store.resetCloudSyncAsync() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This resets the sync connection on this device. Your journals and iCloud data are kept.")
        }
    }

    private var cloudSyncStatusText: String {
        switch syncState.progress.state {
        case .idle: store.data.syncEnabled ? "Ready to Sync" : "Sync Disabled"
        case .running: syncState.progress.phase.title
        case .succeeded: "Up to date"
        case .needsReview: syncState.progress.message
        case .failed: "Sync failed"
        }
    }

    private func retryLocalSave() {
        guard !isRetryingPersistence, store.localPersistenceError != nil else { return }
        isRetryingPersistence = true
        Task {
            defer { isRetryingPersistence = false }
            do { try await store.flushLocalChangesAsync() }
            catch { /* Keep the store's failed write visible until a durable save succeeds. */ }
        }
    }

    private var canResetCloudSync: Bool {
        !store.data.syncEnabled && store.cloudSyncDataAvailable && !syncState.progress.isRunning
    }
}

struct DisplaySettingsView: View {
    @EnvironmentObject private var store: MobileLedgerStore

    var body: some View {
        Form {
            Section {
                Picker("Date Format", selection: Binding(
                    get: { store.data.dateFormat },
                    set: { store.setDateFormat($0) }
                )) {
                    ForEach(AppDateFormat.allCases) { format in
                        Text(format.rawValue).tag(format)
                    }
                }
                Picker("Appearance", selection: Binding(
                    get: { store.data.appearance },
                    set: { store.setAppearance($0) }
                )) {
                    ForEach(AppAppearance.allCases) { appearance in
                        Text(appearance.rawValue).tag(appearance)
                    }
                }
            }
        }
        .navigationTitle("Display")
        .navigationBarTitleDisplayMode(.inline)
        .compactGroupedForm()
    }
}

struct SecuritySettingsView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @ObservedObject private var biometrics = BiometricUnlock.shared

    var body: some View {
        Form {
            Section {
                Label(store.isPasswordLockEnabled ? "Password Lock is enabled" : "Password Lock is off", systemImage: store.isPasswordLockEnabled ? "lock.fill" : "lock.open")
                    .foregroundStyle(store.isPasswordLockEnabled ? .green : .secondary)
                Text("Password locking protects this iPhone app session. Your data remains stored locally, in backups, and in Cloud Sync if enabled.")
                    .foregroundStyle(.secondary)
            }

            if store.isPasswordLockEnabled {
                if let name = biometrics.name {
                    Section {
                        Toggle("Unlock with \(name)", isOn: Binding(get: { biometrics.isEnabled }, set: { enabled in
                            if enabled { Task { try? await biometrics.enable() } } else { biometrics.disable() }
                        })).disabled(biometrics.isAuthenticating)
                    } footer: {
                        Text("Applies to this device only. Your password always works, and is required again if \(name) enrollment changes.")
                    }
                }
                Section("Current Password") {
                    SecureField("Password", text: $currentPassword)
                        .textContentType(.password)

                    Button {
                        store.lockApp()
                        currentPassword = ""
                    } label: {
                        Label("Lock Now", systemImage: "lock")
                    }

                    Button(role: .destructive) {
                        store.disablePasswordLock(password: currentPassword)
                        if store.validationError == nil {
                            biometrics.disable()
                            currentPassword = ""
                        }
                    } label: {
                        Label("Disable Password Lock", systemImage: "lock.open")
                    }
                    .disabled(currentPassword.isEmpty)
                }
            } else {
                Section("Set Password") {
                    SecureField("New Password", text: $newPassword)
                        .textContentType(.newPassword)
                    SecureField("Verify Password", text: $confirmPassword)
                        .textContentType(.newPassword)

                    Button {
                        store.setPasswordLock(password: newPassword, confirmation: confirmPassword)
                        if store.validationError == nil {
                            newPassword = ""
                            confirmPassword = ""
                        }
                    } label: {
                        Label("Set Password", systemImage: "lock")
                    }
                    .disabled(newPassword.isEmpty || confirmPassword.isEmpty)
                }
            }
        }
        .navigationTitle("Security")
        .navigationBarTitleDisplayMode(.inline)
        .compactGroupedForm()
    }
}

struct BackupSettingsView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var backup = MobileBackupController.shared
    @State private var showingImporter = false
    @State private var pendingImport: URL?
    @State private var sharing: SharedBackupFile?

    @State private var showHistory = false

    var body: some View {
        Form {
            Section {
                Button { showHistory = true } label: {
                    Label("Scheduled Backups", systemImage: "clock.arrow.circlepath")
                }.disabled(backup.isRunning)
            }
            .sheet(isPresented: $showHistory) {
                ScrollView { ScheduledBackupsView().environmentObject(store) }
            }
            Section {
                Button { backup.export(using: store) } label: {
                    Label("Export Backup", systemImage: "square.and.arrow.up")
                }.disabled(backup.isRunning)
                if let file = backup.readyFile {
                    Button { sharing = file } label: {
                        Label("Share Prepared Backup", systemImage: "square.and.arrow.up.on.square")
                    }.disabled(backup.isRunning)
                }
                Button { showingImporter = true } label: {
                    Label("Import Backup", systemImage: "square.and.arrow.down")
                }.disabled(backup.isRunning)
            }
            if backup.isRunning {
                Section {
                    ProgressView(backup.title, value: backup.fraction)
                    Text("You can leave this screen while preparation continues. Editing pauses until backup preparation finishes.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Cancel", role: .cancel) { backup.cancel() }
                }.accessibilityIdentifier("backup-progress")
            }
            Section("Included") {
                Label("\(store.orderedLedgers.count) Journals", systemImage: "folder")
                Label("\(store.data.accounts.count) Accounts", systemImage: "list.bullet.rectangle")
                Label("\(store.data.transactions.count) Transactions", systemImage: "arrow.left.arrow.right")
                Label("\(store.data.transactionTemplates.count) Templates", systemImage: "doc.text")
                Label("\(store.backupAttachmentCount) Attachments", systemImage: "paperclip")
            }
            Section {
                Text("Backups include all journals and receipt files in a ZIP. Use the share sheet to save to Files, Dropbox, or another destination. Restoring replaces the current journals and turns Cloud Sync off.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Backup").navigationBarTitleDisplayMode(.inline)
        .compactGroupedForm()
        .onAppear {
            backup.loadPreparedBackup(using: store)
            presentPreparedBackup()
        }
        .onChange(of: backup.readyFile?.id) { presentPreparedBackup() }
        .onChange(of: scenePhase) { presentPreparedBackup() }
        .onChange(of: store.requiresUnlock) { presentPreparedBackup() }
        .sheet(item: $sharing) { file in
            BackupShareSheet(url: file.url) { completed, error in
                sharing = nil
                if let error { backup.statusMessage = "Sharing failed: \(error.localizedDescription)" }
                else if completed { backup.statusMessage = "Backup shared." }
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.financesMobileBackup, .financesBackupPackage, .financesCompressedBackup, .json, .item], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                pendingImport = url
            case .failure(let error): backup.statusMessage = "Import failed: \(error.localizedDescription)"
            }
        }
        .confirmationDialog("Replace Current Journals?", isPresented: Binding(get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } }), titleVisibility: .visible) {
            if let url = pendingImport {
                Button("Restore Backup", role: .destructive) { pendingImport = nil; backup.restore(from: url, using: store) }
            }
            Button("Cancel", role: .cancel) { pendingImport = nil }
        } message: {
            Text("Restore \(pendingImport?.lastPathComponent ?? "this backup")? This replaces all current journals and attachments. Export a backup first if you want to keep them.")
        }
        .alert("Backup", isPresented: Binding(get: { backup.statusMessage != nil }, set: { if !$0 { backup.statusMessage = nil } })) {
            Button("OK") { backup.statusMessage = nil }
        } message: { Text(backup.statusMessage ?? "") }
    }

    private func presentPreparedBackup() {
        guard scenePhase == .active, !store.requiresUnlock, backup.shouldPresentShare, let file = backup.readyFile else { return }
        backup.shouldPresentShare = false
        sharing = file
    }
}

struct FinancesForMacView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @EnvironmentObject private var syncState: MobileCloudSyncState

    var body: some View {
        Form {
            Section("iCloud Sync") {
                if syncState.progress.isRunning {
                    CloudSyncRunningStatus(progress: syncState.progress)
                } else {
                    Label(syncStatusTitle, systemImage: syncStatusIcon)
                        .foregroundStyle(syncStatusColor)
                    if let detail = syncState.progress.detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    store.synchronizeNow()
                } label: {
                    Label("Synchronize Now", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(!store.data.syncEnabled || syncState.progress.isRunning)
            }

            Section("Connection") {
                LabeledContent("Service", value: "iCloud / CloudKit")
                Text("Use the same Apple Account for iCloud on each device.")
                LabeledContent("Sync", value: store.data.syncEnabled ? "Enabled" : "Disabled")
            }

            Section("Current Data") {
                Label("\(store.orderedLedgers.count) Journals", systemImage: "folder")
                Label("\(store.data.transactions.count) Transactions", systemImage: "arrow.left.arrow.right")
                Label("\(store.backupAttachmentCount) Attachments", systemImage: "paperclip")
            }
        }
        .navigationTitle("Finances for Mac")
        .navigationBarTitleDisplayMode(.inline)
        .compactGroupedForm()
    }

    private var syncStatusTitle: String {
        switch syncState.progress.state {
        case .idle:
            store.data.syncEnabled ? "Ready to Sync" : "Sync Disabled"
        case .running:
            syncState.progress.message.isEmpty ? "Synchronizing" : syncState.progress.message
        case .succeeded:
            "Up to date"
        case .needsReview:
            syncState.progress.message
        case .failed:
            syncState.progress.message.isEmpty ? "Sync failed" : syncState.progress.message
        }
    }

    private var syncStatusIcon: String {
        switch syncState.progress.state {
        case .needsReview:
            "exclamationmark.bubble"
        case .failed:
            "icloud.slash"
        case .running:
            syncState.progress.phase.symbol
        case .idle, .succeeded:
            store.data.syncEnabled ? "icloud" : "icloud.slash"
        }
    }

    private var syncStatusColor: Color {
        switch syncState.progress.state {
        case .needsReview:
            .orange
        case .failed:
            .red
        case .running:
            .blue
        case .idle, .succeeded:
            store.data.syncEnabled ? .green : .secondary
        }
    }
}

struct HelpSettingsView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @State private var copiedDiagnostics = false

    var body: some View {
        Form {
            Section("Transactions") {
                helpRow(
                    "Balanced postings",
                    "Every transaction needs at least two postings, and totals must balance to zero for each currency.",
                    "equal.circle"
                )
                helpRow(
                    "Swipe actions",
                    "Swipe left to duplicate or delete. Swipe right to mark an entry cleared or uncleared.",
                    "hand.draw"
                )
                helpRow(
                    "View attachments while editing",
                    "Tap an attachment's name to preview the image or PDF, then close the preview to continue editing.",
                    "paperclip"
                )
            }

            Section("Sharing Receipts") {
                helpRow(
                    "From Photos or Files",
                    "Open an image in Photos or a PDF in Files, tap Share, and choose Finances. Look under More if needed. Choose the journal and accounts, enter the amount and details, then tap Save. Cancel discards the new draft.",
                    "square.and.arrow.up"
                )
                helpRow(
                    "From a screenshot preview",
                    "If Finances is not offered or does not open a draft, save the screenshot to Photos and share it from there, or use a receipt Shortcut.",
                    "photo"
                )
                helpRow(
                    "Receipt Shortcut",
                    "In Shortcuts, add New Transaction with Receipts and set Receipts to Shortcut Input. Enable Show in Share Sheet for images and PDFs. Run that shortcut from the sharing app to open an editable transaction with the receipt attached.",
                    "bolt"
                )
            }

            Section("Accounts") {
                helpRow(
                    "Groups",
                    "Accounts can be nested inside matching account-type groups.",
                    "folder"
                )
                helpRow(
                    "Colors",
                    "Income and expense accounts carry colors in transaction flow views.",
                    "paintpalette"
                )
            }

            Section("Sync and Backup") {
                helpRow(
                    "iCloud Sync",
                    "iCloud sync keeps journals, transactions, templates, and attachments aligned with the Mac app.",
                    "icloud"
                )
                helpRow(
                    "Backups",
                    "Backups include journal data and local attachment files.",
                    "externaldrive"
                )
            }

            Section("Diagnostics") {
                Button {
                    UIPasteboard.general.string = diagnosticSummary
                    copiedDiagnostics = true
                } label: {
                    Label("Copy Diagnostic Summary", systemImage: "doc.on.doc")
                }

                if copiedDiagnostics {
                    Label("Copied", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }

            Section("About") {
                LabeledContent("Version", value: appVersion)
                LabeledContent("Build", value: appBuild)
            }
        }
        .navigationTitle("Help")
        .navigationBarTitleDisplayMode(.inline)
        .compactGroupedForm()
    }

    private func helpRow(_ title: String, _ body: String, _ systemImage: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(.blue)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.body.weight(.semibold))
                Text(body)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var diagnosticSummary: String {
        [
            "Finances Mobile \(appVersion) (\(appBuild))",
            "Journals: \(store.orderedLedgers.count)",
            "Accounts: \(store.data.accounts.count)",
            "Transactions: \(store.data.transactions.count)",
            "Templates: \(store.data.transactionTemplates.count)",
            "Attachments: \(store.backupAttachmentCount)",
            "Sync enabled: \(store.data.syncEnabled)",
            "Sync state: \(store.cloudSyncProgress.state)"
        ].joined(separator: "\n")
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }
}

struct CloudSyncSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: MobileLedgerStore
    @EnvironmentObject private var syncState: MobileCloudSyncState

    var body: some View {
        NavigationStack {
            Form {
                Section("iCloud") {
                    Text("Sign in to the same Apple Account for iCloud on your iPhone, iPad, and Macs. Enable iCloud Drive and allow Finances to use iCloud in system settings.")
                    Text("Journals and receipts sync to your private iCloud database. They count against your iCloud storage.")
                    Text("Sync requires a signed app provisioned for the Finances CloudKit container. Local and unsigned builds can still manage journals and backups.")
                }
                if let detail = syncState.progress.detail, !detail.isEmpty {
                    Section("Sync Details") { Text(detail).font(.footnote).textSelection(.enabled) }
                }
            }
            .navigationTitle("About iCloud Sync")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct SuggestionsSettingsView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @AppStorage("FinancesClone.autocomplete.timeBoost") private var autocompleteTimeBoost = true
    @AppStorage("FinancesClone.templates.suggestions") private var showSuggestedTemplates = true

    var body: some View {
        List {
            Section {
                Toggle("Boost suggestions by weekday and time", isOn: $autocompleteTimeBoost)
                    .onChange(of: autocompleteTimeBoost) { _, _ in
                        store.historicalTextSuggestions.invalidateAll()
                    }
            } header: {
                Text("Autocomplete")
            } footer: {
                Text("Prioritize payees and notes you use around this time of the week.")
            }
            Section {
                Toggle("Show frequent transactions in Add menu", isOn: $showSuggestedTemplates)
            } header: {
                Text("Suggested Templates")
            } footer: {
                Text("Suggest transactions used at least five times in roughly the last two months on the same weekday and hour.")
            }
        }
        .navigationTitle("Suggestions")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ScheduledBackupsView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @Environment(\.dismiss) private var dismiss
    @State private var sharing: SharedBackupFile?
    @State private var history: History?
    @State private var showAll = false
    private let previewCount = 3
    @State private var message = ""
    @State private var busy = false
    @State private var task: Task<Void, Never>?

    struct JournalOption: Decodable, Identifiable, Sendable {
        let id, name, manifestHash: String
        let receipts, transactions: Int
        let bytes: Int64
    }
    struct Snapshot: Decodable, Identifiable, Sendable {
        let id, createdAt, manifestHash: String
        let receipts, transactions: Int
        let bytes: Int64
        let journalOptions: [JournalOption]?
    }
    struct History: Decodable, Sendable {
        let items: [Snapshot]
        let next, status: String
    }
    struct Links: Decodable, Sendable { let links: [String: URL] }
    struct Started: Decodable, Sendable { let ok: Bool }
    struct Manifest: Decodable, Sendable {
        struct Asset: Decodable, Sendable {
            let id: UUID
            let sha256: String
            let size: Int
        }
        let id, journalHash, paymentsHash: String
        let journalID: String?
        let assets: [Asset]
    }

    private func date(_ value: String) -> String {
        let parser = ISO8601DateFormatter()
        if value.contains(".") { parser.formatOptions.insert(.withFractionalSeconds) }
        return parser.date(from: value)?.formatted(date: .abbreviated, time: .shortened) ?? value
    }
    private func snapshotDetails(_ snapshot: Snapshot, latest: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(date(snapshot.createdAt)).font(.subheadline.weight(.medium))
                if latest {
                    Text("Latest").font(.caption.weight(.semibold))
                        .foregroundStyle(.tint)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.1), in: Capsule())
                }
            }
            Text("\(snapshot.transactions) transactions · \(snapshot.receipts) receipts · \(ByteCountFormatter.string(fromByteCount: snapshot.bytes, countStyle: .file))")
                .font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func formats(_ snapshot: Snapshot, journal: JournalOption? = nil) -> some View {
        Button("Reuse verified receipts") { download(snapshot, journal: journal, mode: .smart) }
        Button("Full ZIP") { download(snapshot, journal: journal, mode: .full) }
        Button("Metadata only") { download(snapshot, journal: journal, mode: .metadata) }
    }

    private func downloadMenu(_ snapshot: Snapshot) -> some View {
        Menu("Download") {
            if let options = snapshot.journalOptions, options.count > 1 {
                Menu("All journals") { formats(snapshot) }
                Divider()
                ForEach(options) { journal in
                    let size = ByteCountFormatter.string(fromByteCount: journal.bytes, countStyle: .file)
                    let repeated = options.filter { $0.name == journal.name }.count > 1
                    let name = repeated ? journal.name + " · " + String(journal.id.prefix(8)) : journal.name
                    Menu("\(name) · \(journal.transactions) transactions · \(size)") {
                        formats(snapshot, journal: journal)
                    }
                }
            } else {
                formats(snapshot)
            }
        }
        .fixedSize()
        .disabled(busy)
        .accessibilityLabel("Download backup from \(date(snapshot.createdAt))")
    }

    private func backupList(_ history: History) -> some View {
        // The API returns completed snapshots newest first.
        let items = history.items
        let extra = items.count - previewCount
        return VStack(spacing: 0) {
            if items.isEmpty {
                Text("No completed backups yet.").foregroundStyle(.secondary).padding()
            }
            ForEach(items.prefix(showAll ? items.count : previewCount)) { snapshot in
                let latest = snapshot.id == items.first?.id
                if !latest { Divider() }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        snapshotDetails(snapshot, latest: latest).fixedSize()
                        Spacer(minLength: 0)
                        downloadMenu(snapshot)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        snapshotDetails(snapshot, latest: latest)
                        downloadMenu(snapshot)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
            }
            if extra > 0 {
                Divider()
                Button {
                    showAll.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Text(showAll ? "Show less" : "Show \(extra) more")
                        Image(systemName: showAll ? "chevron.up" : "chevron.down").font(.caption)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.tint)
                .disabled(busy)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.18)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Scheduled backups").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }
            if let history {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Next backup · \(date(history.next))", systemImage: "calendar")
                        .font(.subheadline)
                    Text("Fridays at 10 PM Pacific · Up to five backups for one month")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if history.status == "failed" { Text("Last backup failed. Check your iCloud connection.").foregroundStyle(.red) }
                if history.status == "running" { Label("Backing up…", systemImage: "clock") }
                backupList(history)
                Text("Download all journals or just one. Importing on iPhone replaces all journals. To add a single journal, use Import Journal on Mac.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !message.isEmpty { Text(message).font(.callout).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Button("Refresh") { refresh() }.disabled(busy)
                Spacer()
                if let history {
                    Button("Back Up Now") { refresh(start: true) }
                        .disabled(busy || history.status == "running")
                }
            }
        }
        .padding()

        .onAppear { refresh() }
        .onDisappear { task?.cancel() }
        .sheet(item: $sharing) { file in
            BackupShareSheet(url: file.url) { _, _ in
                try? FileManager.default.removeItem(at: file.url)
                sharing = nil
            }
        }
    }
    private func run(_ block: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = ""
        task = Task { @MainActor in
            defer { busy = false }
            do { try await block() }
            catch is CancellationError {}
            catch { message = "Couldn’t complete this request. Check the signed-in backup account, connection and available storage." }
        }
    }
    private func refresh(start: Bool = false) {
        run {
            if start {
                let _: Started = try await ReceiptAnalysisClient.shared.backupRequest(["action": "start"])
                message = "Requested a new snapshot. Refresh to check progress."
            }
            history = try await ReceiptAnalysisClient.shared.backupRequest(nil)
            if let history, history.items.count <= previewCount { showAll = false }
        }
    }
    enum Mode { case smart, full, metadata }

    private func signed(_ id: String, journal: JournalOption?, hashes: [String]) async throws -> [String: URL] {
        var request: [String: Any] = ["action": "links", "id": id, "hashes": hashes]
        if let journal { request["journalID"] = journal.id }
        let result: Links = try await ReceiptAnalysisClient.shared.backupRequest(request)
        return result.links
    }
    private func download(_ item: Snapshot, journal: JournalOption?, mode: Mode) {
        let suffix = journal.map { selection in
            let safe = String(selection.name.filter { $0.isLetter || $0.isNumber || $0 == " " }.prefix(32))
            return "-" + safe + "-" + String(selection.id.prefix(8))
        } ?? ""
        let filename = "Finances-" + String(item.createdAt.prefix(10)) + suffix + (mode == .metadata ? "-metadata.zip" : ".fin.zip")

        run {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let folder = root.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("Attachments"), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let links = try await signed(item.id, journal: journal, hashes: [])
            let bytes = try await Self.file(nil, remote: links["manifest"], hash: journal?.manifestHash ?? item.manifestHash)
            let manifest = try JSONDecoder().decode(Manifest.self, from: bytes)
            guard manifest.id == item.id, manifest.journalID == journal?.id,
                  manifest.assets.count == (journal?.receipts ?? item.receipts) else { throw URLError(.cannotDecodeContentData) }
            try bytes.write(to: folder.appendingPathComponent("manifest.json"))
            for (key, name, hash) in [("journal","Journal.json",manifest.journalHash),("payments","payment-identities.json",manifest.paymentsHash)] {
                let data = try await Self.file(nil, remote: links[key], hash: hash)
                try await Self.write(data, to: folder.appendingPathComponent(name))
            }
            if mode != .metadata {
                var local: [UUID: URL] = [:]
                if mode == .smart {
                    for row in store.data.transactions where journal == nil || row.ledgerID.uuidString == journal?.id {
                        for asset in row.attachment?.assets ?? [] {
                            local[asset.id] = try? store.cloudKitAttachmentURL(for: asset)
                        }
                    }
                }
                for i in stride(from: 0, to: manifest.assets.count, by: 64) {
                    try Task.checkCancellation()
                    let group = manifest.assets[i..<min(i+64,manifest.assets.count)]
                    message = "Verifying receipts · \(i + 1) of \(manifest.assets.count)"
                    var missing: [Manifest.Asset] = []
                    for asset in group {
                        if let url = local[asset.id], let data = try? await Self.file(url, remote: nil, hash: asset.sha256) {
                            try await Self.saveReceipt(data, asset: asset, folder: folder)
                        } else { missing.append(asset) }
                    }
                    if missing.isEmpty { continue }
                    let urls = try await signed(item.id, journal: journal, hashes: missing.map(\.sha256))
                    for asset in missing {
                        try Task.checkCancellation()
                        let data = try await Self.file(nil, remote: urls[asset.sha256], hash: asset.sha256)
                        try await Self.saveReceipt(data, asset: asset, folder: folder)
                    }
                }
            }
            message = "Preparing archive…"
            let archive = root.appendingPathComponent(String(filename))
            try await Task.detached {
                try FileManager.default.zipItem(at: folder, to: archive, shouldKeepParent: false)
            }.value
            try Task.checkCancellation()
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + filename)
            try FileManager.default.moveItem(at: archive, to: destination)
            sharing = SharedBackupFile(url: destination)
            message = "Prepared verified archive."
        }
    }
    private nonisolated static func file(_ local: URL?, remote: URL?, hash: String) async throws -> Data {
        let data: Data
        if let local { data = try Data(contentsOf: local) }
        else if let remote, remote.scheme == "https", remote.host?.hasSuffix(".amazonaws.com") == true {
            let (body, response) = try await URLSession.shared.data(for: URLRequest(url: remote, cachePolicy: .reloadIgnoringLocalCacheData))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            data = body
        } else { throw URLError(.badURL) }
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == hash else { throw URLError(.cannotDecodeContentData) }
        return data
    }
    private nonisolated static func write(_ bytes: Data, to url: URL) async throws { try bytes.write(to: url) }
    private nonisolated static func saveReceipt(_ data: Data, asset: Manifest.Asset, folder: URL) async throws {
        guard data.count == asset.size else { throw URLError(.cannotDecodeContentData) }
        try data.write(to: folder.appendingPathComponent("Attachments/attachment_asset_" + asset.id.uuidString))
    }
}
