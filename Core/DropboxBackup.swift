import CryptoKit
import Foundation
import ZIPFoundation

struct BackupManifest: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let id: UUID
        let sha256: String
        let size: Int
    }
    let version: Int
    let id, journalHash, paymentsHash: String
    let journalID: String?
    let assets: [Asset]
}

/// One completed snapshot inside a journal folder selected in Files.
/// The server writes the manifest last and includes its SHA-256 in the folder name.
struct DropboxBackup: Sendable {
    let date, id: String
    private let digest: String
    var directory: String { "\(date)_\(id)_\(digest)" }

    private static let invalid = ScheduledBackupError(message: "The Dropbox backup failed verification. Sync the complete journal folder and try again.")

    private static func isHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func directoryExists(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink == false
    }

    private static func fileSize(_ url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize else { throw invalid }
        return size
    }

    static func copies(in folder: URL) throws -> [Self] {
        let backups = folder.appendingPathComponent("Backups")
        guard directoryExists(backups) else { return [] }
        let entries = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
        var copies: [Self] = []
        for entry in entries {
            let parts = entry.lastPathComponent.components(separatedBy: "_")
            guard parts.count == 3, parts[0].wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
                  UUID(uuidString: parts[1]) != nil, isHash(parts[2]), directoryExists(entry),
                  (try? fileSize(entry.appendingPathComponent("manifest.json"))) != nil else { continue }
            copies.append(Self(date: parts[0], id: parts[1], digest: parts[2]))
        }
        return copies.sorted { $0.directory > $1.directory }
    }

    func rebuild(in folder: URL, progress: Progress) throws -> URL {
        let backups = folder.appendingPathComponent("Backups")
        let source = backups.appendingPathComponent(directory)
        let receipts = folder.appendingPathComponent("Receipts")
        let manifestFile = source.appendingPathComponent("manifest.json")
        guard Self.directoryExists(backups), Self.directoryExists(source),
              try Self.fileSize(manifestFile) <= BackupArchive.maximumMetadataSize else { throw Self.invalid }
        let raw = try Data(contentsOf: manifestFile)
        guard SHA256.hash(data: raw).map({ String(format: "%02x", $0) }).joined() == digest,
              let manifest = try? JSONDecoder().decode(BackupManifest.self, from: raw),
              manifest.version == 1, manifest.id == id, UUID(uuidString: manifest.journalID ?? "") != nil,
              Set(manifest.assets.map(\.id)).count == manifest.assets.count,
              manifest.assets.isEmpty || Self.directoryExists(receipts) else { throw Self.invalid }

        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString)-Finances-\(date)-\(id.prefix(8)).fin.zip")
        progress.totalUnitCount = Int64(manifest.assets.count) + 2
        do {
            let zip = try Archive(url: output, accessMode: .create)
            try zip.addEntry(with: "manifest.json", type: .file, uncompressedSize: Int64(raw.count)) { offset, count in
                raw.subdata(in: Int(offset)..<(Int(offset) + count))
            }

            // Verify the same bytes that enter the ZIP, one bounded chunk at a time.
            func add(_ file: URL, as name: String, hash: String, size: Int? = nil) throws {
                try BackupArchive.checkCancellation(progress)
                let length = try Self.fileSize(file)
                guard size == nil || length == size else { throw Self.invalid }
                let input = try FileHandle(forReadingFrom: file)
                defer { try? input.close() }
                var hasher = SHA256()
                try zip.addEntry(with: name, type: .file, uncompressedSize: Int64(length),
                                 bufferSize: BackupArchive.bufferSize) { _, count in
                    try BackupArchive.checkCancellation(progress)
                    let chunk = try input.read(upToCount: count) ?? Data()
                    guard chunk.count == count else { throw Self.invalid }
                    hasher.update(data: chunk)
                    return chunk
                }
                guard hasher.finalize().map({ String(format: "%02x", $0) }).joined() == hash else { throw Self.invalid }
                progress.completedUnitCount += 1
            }
            try add(source.appendingPathComponent("Journal.json"), as: "Journal.json", hash: manifest.journalHash)
            try add(source.appendingPathComponent("payment-identities.json"), as: "payment-identities.json", hash: manifest.paymentsHash)
            for asset in manifest.assets {
                guard Self.isHash(asset.sha256) else { throw Self.invalid }
                try add(receipts.appendingPathComponent(asset.sha256), as: "Attachments/attachment_asset_" + asset.id.uuidString,
                        hash: asset.sha256, size: asset.size)
            }
            try BackupArchive.checkCancellation(progress)
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        return output
    }
}
