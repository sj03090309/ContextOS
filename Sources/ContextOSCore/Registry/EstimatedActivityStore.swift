import Foundation
import Darwin
import ContextOSUsage

/// One aggregate day, <=16 KiB, private candidate directory. No raw events or
/// identifiers and no active interval persistence. Called only after opt-in.
public enum EstimatedActivityStore {
    public static func read(from file: URL) throws -> EstimatedActivitySnapshot? {
        try bytes(of: file).map(decode)
    }
    /// `read`, but a file of ours that no longer holds an aggregate is renamed
    /// and kept, so a damaged day does not stop every later one. A link,
    /// another owner or a refused read still throws and changes nothing.
    public static func readSettingDamagedAside(from file: URL, now: Date = Date()) throws -> EstimatedActivitySnapshot? {
        guard let data = try bytes(of: file) else { return nil }
        if let value = try? decode(data) { return value }
        let kept = file.appendingPathExtension("unreadable-\(Int(now.timeIntervalSince1970))")
        guard renamex_np(file.path, kept.path, UInt32(RENAME_EXCL)) == 0 else { throw BridgeError.unsafeLocation }
        return nil
    }
    private static func bytes(of file: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        var st = stat()
        guard lstat(file.path, &st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFREG else { throw BridgeError.unsafeLocation }
        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        return try handle.read(upToCount: maximumBytes + 1) ?? Data()
    }
    private static let maximumBytes = 16384
    private static func decode(_ data: Data) throws -> EstimatedActivitySnapshot {
        guard data.count <= maximumBytes else { throw BridgeError.invalidPacket }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["version","day","timeZoneID","estimatedNanoseconds","phase","partial","idleSeconds","generatedAt"]) else { throw BridgeError.invalidPacket }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let value = try decoder.decode(EstimatedActivitySnapshot.self, from: data)
        guard value.version == 1, value.idleSeconds == 300, value.day.utf8.count == 10,
              value.timeZoneID.utf8.count <= 128, TimeZone(identifier: value.timeZoneID) != nil,
              value.estimatedNanoseconds.map({ $0 <= 93_600_000_000_000 }) ?? true else { throw BridgeError.invalidPacket }
        return value
    }
    /// Called only by the successfully bound production receiver. Never overwrites
    /// the destination or deletes the legacy candidate aggregate.
    @discardableResult public static func importLegacyIfAbsent(from legacy: URL, to destination: URL, now: Date, timeZone: TimeZone) throws -> Bool {
        guard !FileManager.default.fileExists(atPath: destination.path),
              let value = try read(from: legacy), value.estimatedNanoseconds != nil,
              value.day == EstimatedActivitySnapshot.dayKey(now, zone: timeZone),
              value.timeZoneID == timeZone.identifier else { return false }
        var ledger = EstimatedActivityLedger(now: now, timeZone: timeZone)
        ledger.restore(value, now: now, timeZone: timeZone)
        try write(ledger.snapshot, to: destination)
        return true
    }
    public static func write(_ value: EstimatedActivitySnapshot, to file: URL) throws {
        var st = stat()
        guard lstat(file.deletingLastPathComponent().path, &st) == 0, st.st_uid == getuid(),
              st.st_mode & S_IFMT == S_IFDIR, st.st_mode & 0o077 == 0 else { throw BridgeError.unsafeLocation }
        if FileManager.default.fileExists(atPath: file.path) { _ = try read(from: file) }
        else if lstat(file.path, &st) == 0 { throw BridgeError.unsafeLocation } // dangling symlink
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(value); guard data.count <= 16384 else { throw BridgeError.invalidPacket }
        try data.write(to: file, options: .atomic)
        guard chmod(file.path, 0o600) == 0 else { throw BridgeError.unsafeLocation }
    }
}
