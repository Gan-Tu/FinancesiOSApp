import SwiftUI

struct BackupPreferences: View {
    let backups: ScheduledBackupStore
    let schedule: BackupSchedule
    let latest, journals: [BackupJournal]
    let working: Bool
    @Binding var message: String
    @State private var choosingJournals = false
    @State private var showingDropbox = false

    var body: some View {
        let count = journals.filter { !schedule.excludedIDs.contains($0.id) }.count
        Button {
            choosingJournals = true
        } label: {
            LabeledContent {
                Text("\(count) of \(journals.count)")
            } label: {
                SettingsIconLabel(title: "Journals to Back Up", systemImage: "checklist", tint: .teal)
            }
        }
        .disabled(working || !backups.canChange || journals.isEmpty)
        .accessibilityIdentifier("backup-selection")
        .sheet(isPresented: $choosingJournals) {
            BackupJournalPicker(backups: backups, schedule: schedule, journals: journals, message: $message)
                .id(schedule.revision)
        }

        Button {
            showingDropbox = true
        } label: {
            SettingsIconLabel(title: "Dropbox Copies", systemImage: "square.on.square", tint: .blue)
        }
        .disabled(working || backups.status != .ready)
        .accessibilityIdentifier("backup-dropbox")
        .sheet(isPresented: $showingDropbox) {
            DropboxCopiesView(latest: latest, live: journals, excludedIDs: schedule.excludedIDs)
        }
    }
}

private struct BackupJournalPicker: View {
    @Environment(\.dismiss) private var dismiss
    let backups: ScheduledBackupStore
    let schedule: BackupSchedule
    let journals: [BackupJournal]
    @Binding var message: String
    @State private var draft: Set<String>?
    private var excluded: Set<String> { draft ?? schedule.excludedIDs }

    var body: some View {
        let empty = journals.allSatisfy { excluded.contains($0.id) }
        NavigationStack {
            Form {
                Section {
                    ForEach(journals) { journal in
                        Toggle(journal.label(in: journals), isOn: Binding(
                            get: { !excluded.contains(journal.id) },
                            set: { include in
                                var ids = excluded
                                if include { ids.remove(journal.id) } else { ids.insert(journal.id) }
                                draft = ids
                            }
                        ))
                        .accessibilityIdentifier("backup-include-\(journal.id)")
                    }
                } footer: {
                    if empty {
                        Text("Keep at least one journal selected.").foregroundStyle(.red)
                    }
                    Text("New journals are included by default. Turning a journal off pauses its Dropbox copies and keeps its folder. Previous backups and local exports stay unchanged.")
                }
            }
            .disabled(!backups.canChange)
            .compactGroupedForm()
            .navigationTitle("Journals to Back Up")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(backups.status == .saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if backups.status == .saving {
                        ProgressView()
                    } else {
                        Button("Save") { save() }
                            .disabled(!backups.canChange || empty || excluded == schedule.excludedIDs)
                    }
                }
            }
        }
        .interactiveDismissDisabled(backups.status == .saving)
    }

    private func save() {
        Task {
            do {
                try await backups.saveSchedule(schedule, excluding: excluded, journals: journals) { body in
                    try await ReceiptAnalysisClient.shared.backupRequest(body)
                }
                message = "Journal selection saved for future backups."
            } catch is CancellationError {
                return
            } catch {
                message = (error as? ScheduledBackupError)?.message ?? "Couldn’t save journal settings. Refresh and try again."
            }
            dismiss()
        }
    }
}

private struct DropboxCopiesView: View {
    @Environment(\.dismiss) private var dismiss
    let latest, live: [BackupJournal]
    let excludedIDs: Set<String>
    @State private var settings: DropboxSettings?
    @State private var edits: [String: String] = [:]
    @State private var code = ""
    @State private var working = false
    @State private var confirmingDisconnect = false
    @State private var message = ""
    @State private var failure = ""

    var body: some View {
        NavigationStack {
            Form {
                if let settings {
                    if let email = settings.email {
                        account(email, settings: settings)
                        folders(settings)
                    } else {
                        connection(settings)
                    }
                } else if !working {
                    Button("Retry Dropbox") { run() }
                }
                if !message.isEmpty || !failure.isEmpty || settings?.error != nil {
                    Section {
                        if !message.isEmpty { Text(message) }
                        if let error = settings?.error { Text(error).foregroundStyle(.red) }
                        if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
                    }.font(.subheadline)
                }
            }
            .disabled(working)
            .compactGroupedForm()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Dropbox Copies")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(edits.isEmpty ? "Done" : "Cancel") { dismiss() }
                        .disabled(working && settings != nil)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if working {
                        ProgressView().accessibilityLabel("Updating Dropbox")
                    } else {
                        Button { run() } label: {
                            Label("Refresh Dropbox Status", systemImage: "arrow.clockwise")
                        }
                        .disabled(!edits.isEmpty)
                    }
                }
            }
            .alert("Disconnect Dropbox?", isPresented: $confirmingDisconnect) {
                Button("Stop and Disconnect", role: .destructive) { run(.disconnect) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This stops all copies and forgets the account and folders. Existing Dropbox files and your scheduled journal selection stay in place.")
            }
            .task { if settings == nil { await request(nil) } }
        }
        .interactiveDismissDisabled(!edits.isEmpty || (working && settings != nil))
    }

    private func connection(_ settings: DropboxSettings) -> some View {
        Section {
            if let link = settings.authorizationURL {
                Link(destination: link) {
                    Label("Authorize in Dropbox", systemImage: "arrow.up.right.square")
                }
                SecureField("Paste one-time code", text: $code)
                    .textContentType(.oneTimeCode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Finish Connecting") { run(.connect(code)) }
                    .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Start Over") { run(.begin) }
            } else {
                Button("Connect Dropbox") { run(.begin) }
            }
        } footer: {
            if settings.authorizationURL != nil {
                Text("Allow access in Dropbox, then return here and paste the code within ten minutes.")
            } else {
                Text("Keep a separate copy of each selected journal. Unchanged receipts are reused in that journal’s folder.")
            }
        }
        .disabled(settings.busy)
    }

    private func account(_ email: String, settings: DropboxSettings) -> some View {
        Section {
            LabeledContent("Account", value: email)
            if settings.busy { ProgressView("Copying…") }
            if let checked = settings.checked, let date = ScheduledBackupStore.date(checked) {
                LabeledContent("Last Check", value: date.formatted(date: .abbreviated, time: .shortened))
            }
            Button("Disconnect Dropbox", role: .destructive) { confirmingDisconnect = true }
        } footer: {
            Text("Choose a separate private folder for each journal. Anyone with access can read its financial data and receipts. Files stay in Dropbox until you remove them.")
        }
    }

    private func folders(_ settings: DropboxSettings) -> some View {
        let journals = settings.journals(latest: latest, live: live)
        let enabled = settings.targets.contains { !excludedIDs.contains($0.id) }
        return Section {
            if journals.isEmpty {
                Text("Complete a scheduled backup or use Back Up Now to choose folders.")
                    .foregroundStyle(.secondary)
            }
            ForEach(journals) { journal in
                let saved = settings.targets.first { $0.id == journal.id }
                let paused = excludedIDs.contains(journal.id)
                let name = journal.label(in: journals)
                VStack(alignment: .leading, spacing: 6) {
                    Text(name).font(.subheadline.weight(.medium))
                    TextField("/Backups/Journal", text: Binding(
                        get: { settings.folder(for: journal.id, edits: edits, excluding: excludedIDs) },
                        set: { path in
                            edits[journal.id] = path == (saved?.folder ?? "") ? nil : path
                            message = ""
                            failure = ""
                        }
                    ))
                    .accessibilityLabel("Dropbox folder for \(name)")
                    .accessibilityIdentifier("dropbox-folder-\(journal.id)")
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(paused)
                    if paused {
                        Text("Paused · Excluded from scheduled backups").font(.footnote).foregroundStyle(.secondary)
                    } else if let issue = saved?.issue {
                        Text(issue).font(.footnote).foregroundStyle(.red)
                    }
                    if let last = saved?.lastCopy, let date = ScheduledBackupStore.date(last) {
                        Text("Last snapshot copied · \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 4)
            }
            if !journals.isEmpty {
                Button("Save Folders") {
                    run(.save(journals: journals, edits: edits, excludedIDs: excludedIDs))
                }.disabled(edits.isEmpty)
                if edits.isEmpty {
                    Button("Sync Now") { run(.sync) }.disabled(!enabled)
                } else {
                    Button("Discard Edits") { run() }
                }
            }
        } header: {
            Text("Journal Folders")
        } footer: {
            Text("Saving starts with the latest backup. Future backups copy automatically. Clear a path to stop copying that journal.")
        }
        .disabled(settings.busy)
    }

    private func run(_ action: DropboxSettings.Action? = nil) {
        Task { await request(action) }
    }

    private func fetch(_ body: [String: Any]) async throws -> DropboxSettings {
        #if DEBUG
        if body["action"] as? String == "dropbox", CommandLine.arguments.contains("--demo"),
           let fixture = ProcessInfo.processInfo.environment["FINANCES_TEST_DROPBOX"] {
            return try JSONDecoder().decode(DropboxSettings.self, from: Data(fixture.utf8))
        }
        #endif
        return try await ReceiptAnalysisClient.shared.backupRequest(body)
    }

    private func request(_ action: DropboxSettings.Action?) async {
        guard !working else { return }
        working = true
        defer { working = false }
        message = ""
        failure = ""
        do {
            let body: [String: Any]
            if let action {
                guard let settings else { return }
                body = try settings.request(action)
            } else {
                body = ["action": "dropbox"]
            }
            let updated = try await fetch(body)
            try Task.checkCancellation()
            settings = updated
            edits = [:]
            code = ""
            if let warning = updated.warning {
                message = warning
            } else if updated.queued == true {
                message = "Copy queued. You can close this screen."
            } else if case .save = action {
                message = "Automatic copies are off."
            } else if case .begin = action, updated.authorizationURL == nil {
                failure = "Couldn’t verify the Dropbox authorization link. Try connecting again."
            }
        } catch is CancellationError {
            return
        } catch {
            failure = (error as? ScheduledBackupError)?.message ?? "Couldn’t update Dropbox. Check your connection and try again."
        }
    }
}
