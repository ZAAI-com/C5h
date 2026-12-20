import C5hCore
import CryptoKit
import Foundation
import GRDB
import Security

struct LocalArchive: Sendable {
    let directory: URL
    let key: SymmetricKey

    init(directory: URL, testKey: SymmetricKey?) throws {
        self.directory = directory
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        if let testKey {
            key = testKey
            return
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.zaai.c5h.archive",
            kSecAttrAccount as String: "Local history v1",
        ]
        var search = query
        search[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &item)
        if status == errSecSuccess, let bytes = item as? Data, bytes.count == 32 {
            key = SymmetricKey(data: bytes)
        } else if status == errSecItemNotFound {
            guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent("key-check").path)
            else { throw ArchiveError.key }
            let generated = SymmetricKey(size: .bits256)
            var add = query
            add[kSecValueData as String] = generated.withUnsafeBytes { Data($0) }
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw ArchiveError.key }
            key = generated
        } else {
            throw ArchiveError.key
        }
        let check = directory.appendingPathComponent("key-check")
        if FileManager.default.fileExists(atPath: check.path) {
            _ = try open(Data(contentsOf: check))
        } else {
            try seal(Data("C5h".utf8)).write(to: check, options: .atomic)
        }
    }

    func seal(_ data: Data) throws -> Data {
        let bytes = try (data as NSData).compressed(using: .lzfse) as Data
        guard let combined = try AES.GCM.seal(bytes, using: key).combined else { throw ArchiveError.key }
        return combined
    }

    func open(_ data: Data) throws -> Data {
        let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key)
        return try (bytes as NSData).decompressed(using: .lzfse) as Data
    }

    func name(_ data: Data) -> String {
        HMAC<SHA256>.authenticationCode(for: data, using: key).map { String(format: "%02x", $0) }.joined()
    }

    func path(_ id: String) throws -> URL {
        guard id.count == 64, id.allSatisfy(\.isHexDigit) else { throw ArchiveError.invalid }
        return directory.appendingPathComponent(id)
    }

    // Small encrypted records stay in SQLite to avoid millions of tiny files.
    func put(_ data: Data, db: GRDB.Database) throws -> String {
        let id = name(data)
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM archive_content WHERE id=?)", arguments: [id])
            == true
        {
            return id
        }
        let sealed = try seal(data)
        let external = sealed.count > 65536
        if external { try sealed.write(to: path(id), options: .atomic) }
        try db.execute(
            sql: "INSERT INTO archive_content VALUES(?,?,?)",
            arguments: [id, external ? nil : sealed, sealed.count])
        return id
    }

    func read(id: String, inline: Data?) throws -> Data {
        let data = try open(inline ?? Data(contentsOf: path(id)))
        guard name(data) == id else { throw ArchiveError.invalid }
        return data
    }
}

public enum ArchiveError: LocalizedError {
    case listener, key, invalid, identity, busy, changed, capacity, missing
    public var errorDescription: String? {
        switch self {
        case .listener: "Could not start the local OTLP receiver on port 14318."
        case .key: "Cannot access the local archive key. Unlock the login keychain and retry."
        case .invalid: "Archive data could not be verified."
        case .identity: "Account unavailable or changed. Verify the selected profile in Data Collection."
        case .busy: "Another scan is running."
        case .changed: "Collection settings changed. Restart the scan."
        case .capacity: "Archive size limit reached. Increase the limit or delete history."
        case .missing: "The profile directory is unavailable."
        }
    }
}
