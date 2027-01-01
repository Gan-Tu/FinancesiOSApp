import SwiftUI
import UniformTypeIdentifiers

struct DropboxRecoveryView: View {
    @EnvironmentObject private var store: MobileLedgerStore
    @State private var picking = false
    @State private var folder: URL?
    @State private var copies: [DropboxBackup] = []
    @State private var progress: Progress?
    @State private var message = ""
    @State private var sharing: SharedBackupFile?

    var body: some View {
        Form {
            Section {
                Button { picking = true } label: {
                    Label(folder?.lastPathComponent ?? "Choose Journal Folder", systemImage: "folder")
                }
                .disabled(progress != nil)
            } footer: {
                Text("In Files, choose one downloaded Dropbox journal folder containing Backups and Receipts. Finances verifies the files on this device and creates a ZIP to share or save.")
            }
            if let progress {
                Section {
                    ProgressView(progress)
                    Button("Cancel", role: .cancel) { progress.cancel() }
                }
            }
            if !message.isEmpty { Text(message).font(.subheadline) }
            if let folder, !copies.isEmpty {
                Section {
                    ForEach(copies, id: \.directory) { copy in
                        Button { read(folder, copy: copy) } label: {
                            Label("\(copy.date) · \(copy.id.prefix(8))", systemImage: "doc.zipper")
                        }
                    }
                } header: {
                    Text("Choose a Backup · Pacific Time")
                } footer: {
                    Text("To restore the saved ZIP, use Import Backup. On iPhone and iPad, importing one journal replaces all current journals.")
                }
                .disabled(progress != nil)
            }
        }
        .compactGroupedForm()
        .navigationTitle("Rebuild a Dropbox Backup")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                folder = url
                copies = []
                read(url)
            case .failure(let error):
                message = error.localizedDescription
            }
        }
        .onDisappear { progress?.cancel() }
        .sheet(item: $sharing) { file in
            BackupShareSheet(url: file.url) { completed, error in
                sharing = nil
                if let error { message = error.localizedDescription }
                else if completed { message = "Verified ZIP shared." }
            }
            .onDisappear { try? FileManager.default.removeItem(at: file.url) }
        }
    }

    private enum ResultFile: Sendable {
        case list([DropboxBackup])
        case zip(URL)
    }

    private func read(_ url: URL, copy: DropboxBackup? = nil) {
        guard progress == nil else { return }
        let work = Progress(totalUnitCount: -1)
        progress = work
        message = copy == nil ? "Looking for backups…" : "Verifying files and preparing ZIP…"
        Task {
            defer { progress = nil }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try Self.coordinatedRead(url, copy: copy, progress: work)
                }.value
                message = ""
                switch result {
                case .list(let items):
                    guard !work.isCancelled else { return }
                    copies = items
                    if items.isEmpty { message = "No completed backups found. Choose the folder containing Backups and Receipts." }
                case .zip(let file):
                    guard !work.isCancelled, !store.requiresUnlock else {
                        try? FileManager.default.removeItem(at: file)
                        return
                    }
                    sharing = SharedBackupFile(url: file)
                }
            } catch is CancellationError {
                message = ""
            } catch {
                message = (error as? ScheduledBackupError)?.message
                    ?? "Couldn’t read this backup. Download the complete journal folder and check available storage."
            }
        }
    }

    private nonisolated static func coordinatedRead(_ folder: URL, copy: DropboxBackup?, progress: Progress) throws -> ResultFile {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        var error: NSError?
        var result: Result<ResultFile, Error>?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .withoutChanges, error: &error) { url in
            result = Result {
                try BackupArchive.checkCancellation(progress)
                if let copy { return .zip(try copy.rebuild(in: url, progress: progress)) }
                return .list(try DropboxBackup.copies(in: url))
            }
        }
        if let error { throw error }
        guard let result else { throw URLError(.cannotOpenFile) }
        return try result.get()
    }
}
