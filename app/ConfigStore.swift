//
//  ConfigStore.swift
//  SiriRemote
//
//  Product-level configuration boundary. The fixed button layout is code-owned; only touch and
//  circular-scroll preferences and voice destination are persisted.
//

import Foundation

enum ConfigStore {
    enum ProductError: LocalizedError {
        case invalidFile(String)

        var errorDescription: String? {
            switch self {
            case .invalidFile(let detail):
                return L("Configuration file could not be read: %@", detail)
            }
        }
    }

    @MainActor static private(set) var lastLoadError: String?

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SiriRemote", isDirectory: true)
    }

    static var path: URL {
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return directory.appendingPathComponent("config.jsonc")
    }

    private static func readIfPresent(_ file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    static func loadOrBootstrapText(at file: URL = path) throws -> String {
        guard let data = try readIfPresent(file) else {
            try writeDefaultTemplate(to: file)
            return defaultTemplate
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ProductError.invalidFile(CocoaError(.fileReadInapplicableStringEncoding).localizedDescription)
        }
        if isRetiredSchemaConfig(text) {
            let archived = try archiveRetiredConfig(at: file)
            try writeDefaultTemplate(to: file)
            NSLog("[SiriRemote] archived retired configuration at \(archived.path)")
            return defaultTemplate
        }
        return text
    }

    @MainActor
    static func loadConfig(at file: URL = path) -> Config {
        do {
            let config = try loadAndValidate(loadOrBootstrapText(at: file))
            lastLoadError = nil
            return config
        } catch {
            lastLoadError = error.localizedDescription
            NSLog("[SiriRemote] config rejected: \(error.localizedDescription)")
            return (try? loadAndValidate(defaultTemplate)) ?? Config()
        }
    }

    static func loadAndValidate(_ text: String) throws -> Config {
        do {
            return try ConfigLoader.load(text)
        } catch {
            throw ProductError.invalidFile(error.localizedDescription)
        }
    }

    @MainActor static func clearLoadError() {
        lastLoadError = nil
    }

    static func save(_ config: Config, to file: URL = path) throws {
        let serialized = try ConfigWriter.serialize(config)
        _ = try ConfigLoader.load(serialized)
        if let existing = try readIfPresent(file) {
            // A deliberate settings change may repair a damaged file. Keep its
            // exact bytes, without losing the last known good backup.
            let valid = String(data: existing, encoding: .utf8).flatMap { try? ConfigLoader.load($0) } != nil
            let backup = valid ? file.appendingPathExtension("bak")
                : file.deletingLastPathComponent().appendingPathComponent("config.rejected-\(UUID()).jsonc")
            try existing.write(to: backup, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        }
        try serialized.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// Mapping/profile builds used additional top-level objects and settings. They are deliberately
    /// not migrated: preserve the old file, then start from the small first-release schema.
    private static func isRetiredSchemaConfig(_ text: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: Data(JSONC.strip(text).utf8)),
              let root = object as? [String: Any] else { return false }
        if Set(root.keys) != Set(["settings"]) { return true }
        guard let settings = root["settings"] as? [String: Any] else { return false }
        let retired = ["defaultMode", "doubaoInputSourceID", "holdThreshold", "doubleTapWindow"]
        return retired.contains { settings[$0] != nil }
    }

    private static func archiveRetiredConfig(at file: URL) throws -> URL {
        let directory = file.deletingLastPathComponent()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        var archive = directory.appendingPathComponent(
            "config.retired-\(formatter.string(from: Date())).jsonc"
        )
        if FileManager.default.fileExists(atPath: archive.path) {
            archive = directory.appendingPathComponent(
                "config.retired-\(UUID().uuidString.lowercased()).jsonc"
            )
        }
        try FileManager.default.moveItem(at: file, to: archive)
        return archive
    }

    private static func writeDefaultTemplate(to file: URL) throws {
        // A different process may have recreated the file after the read.
        try Data(defaultTemplate.utf8).write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    static let defaultTemplate = """
    {
      "settings": {
        "voiceTarget": "doubao",
        "touchEnabled": true,
        "cursorSpeed": 0.6,
        "cursorDeadzone": 0.006,
        "accelMin": 0.4,
        "accelMax": 2.6,
        "accelLowSpeed": 0.008,
        "accelHighSpeed": 0.06,
        "accelCurve": 1.0,
        "clickRiseThreshold": 0.1,
        "pressMoveMax": 0.025,
        "circularScroll": {
          "enabled": true,
          "minRadius": 0.35,
          "startThreshold": 0.35,
          "pixelsPerRadian": 75,
          "scrollEase": 0.3,
          "invert": false
        }
      }
    }
    """
}
