import Foundation

/// Watch the directory for replacements and the file for in-place writes.
/// Keeping the directory descriptor open covers arbitrarily long delete/create gaps.
final class ConfigFileWatcher {
    private let url: URL
    private let onChange: () -> Void
    private var directory: DispatchSourceFileSystemObject?
    private var file: DispatchSourceFileSystemObject?
    private var inode: ino_t?
    private var pendingReload: DispatchWorkItem?

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
        directory = watch(url.deletingLastPathComponent(), events: [.write, .rename, .delete]) {
            [weak self] in self?.refresh()
        }
        refresh(initial: true)
    }

    private func watch(_ path: URL, events: DispatchSource.FileSystemEvent,
                       handler: @escaping () -> Void) -> DispatchSourceFileSystemObject? {
        let fd = open(path.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: events, queue: .main)
        source.setEventHandler(handler: handler)
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private func refresh(initial: Bool = false) {
        var info = stat()
        let current = stat(url.path, &info) == 0 ? info.st_ino : nil
        guard inode != current || (current != nil && file == nil) else { return }
        file?.cancel()
        file = nil
        inode = current
        if current != nil {
            file = watch(url, events: [.write, .rename, .delete, .attrib]) { [weak self] in
                self?.refresh()
                self?.debounce()
            }
        }
        if !initial { debounce() }
    }

    private func debounce() {
        pendingReload?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingReload = nil
            self?.onChange()
        }
        pendingReload = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    deinit {
        pendingReload?.cancel()
        file?.cancel()
        directory?.cancel()
    }
}
