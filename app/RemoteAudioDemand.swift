import Foundation

/// One authenticated XPC lease per physical voice session; no caller-supplied PID is published.
final class RemoteAudioDemand {
    private var session: UInt64?

    @discardableResult
    func begin(session: UInt64, serviceID: UInt64) -> Bool {
        guard serviceID != 0, srm_capture_set_active(1, session, serviceID) == 0 else { return false }
        self.session = session
        return true
    }

    func seal(session: UInt64, endFrame: UInt64) {
        guard self.session == session else { return }
        srm_capture_seal(session, endFrame)
    }

    func end(session: UInt64) {
        guard self.session == session else { return }
        _ = srm_capture_set_active(0, session, 0)
        self.session = nil
    }

    deinit {
        if let session { _ = srm_capture_set_active(0, session, 0) }
    }
}
