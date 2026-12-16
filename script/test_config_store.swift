import Foundation

@main
enum ConfigTests {
    static func expectFailure(_ operation: () throws -> Void) {
        do { try operation(); fatalError("unexpected success") } catch {}
    }

    @MainActor
    static func main() throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let file = dir.appendingPathComponent("config.jsonc")
        let backup = file.appendingPathExtension("bak")
        let manager = FileManager.default
        func bytes(_ path: URL) -> Data { try! Data(contentsOf: path) }
        func pause(_ seconds: TimeInterval) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }

        let initial = try ConfigStore.loadOrBootstrapText(at: file)
        precondition(initial == ConfigStore.defaultTemplate)
        let broken = Data([0xff, 0xfe, 0x80])
        try broken.write(to: file)
        expectFailure { _ = try ConfigStore.loadOrBootstrapText(at: file) }
        _ = ConfigStore.loadConfig(at: file)
        precondition(bytes(file) == broken && ConfigStore.lastLoadError != nil)
        try ConfigStore.save(Config(), to: file)
        let rejected = try manager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("config.rejected-") }
        precondition(rejected.count == 1 && bytes(rejected[0]) == broken)
        let previous = bytes(file)
        let changed = Config(settings: .init(voiceTarget: .typeless))
        try manager.createDirectory(at: backup, withIntermediateDirectories: false)
        expectFailure { try ConfigStore.save(changed, to: file) }
        precondition(bytes(file) == previous)
        try manager.removeItem(at: backup)
        try ConfigStore.save(changed, to: file)
        precondition(bytes(backup) == previous)
        precondition(ConfigStore.loadConfig(at: file) == changed && ConfigStore.lastLoadError == nil)
        try manager.removeItem(at: file)
        try manager.createDirectory(at: file, withIntermediateDirectories: false)
        expectFailure { _ = try ConfigStore.loadOrBootstrapText(at: file) }
        expectFailure { try ConfigStore.save(changed, to: file) }
        try manager.removeItem(at: file)
        print("PASS bootstrap, non-UTF8 preservation, read and backup failure, recoverable save")

        var observations: [String] = []
        let watcher = ConfigFileWatcher(url: file) {
            observations.append((try? String(contentsOf: file, encoding: .utf8)) ?? "missing")
        }
        func waitFor(_ expected: String) {
            let deadline = Date().addingTimeInterval(2)
            while observations.last != expected && Date() < deadline { pause(0.025) }
            precondition(observations.last == expected, "expected \(expected), saw \(observations)")
        }
        try "first".write(to: file, atomically: true, encoding: .utf8)
        waitFor("first")
        try "second".write(to: file, atomically: true, encoding: .utf8)
        waitFor("second")
        try manager.removeItem(at: file)
        waitFor("missing")
        pause(0.35)
        try "third".write(to: file, atomically: true, encoding: .utf8)
        waitFor("third")
        try Data("fourth".utf8).write(to: file)
        waitFor("fourth")
        try manager.removeItem(at: file)
        pause(0.025)
        try "fifth".write(to: file, atomically: true, encoding: .utf8)
        waitFor("fifth")
        let count = observations.count
        try Data().write(to: dir.appendingPathComponent("unrelated"))
        pause(0.35)
        precondition(observations.count == count)
        withExtendedLifetime(watcher) {}
        print("PASS initial absence, atomic rename, long and short gaps, in-place write, unrelated files")
    }
}
