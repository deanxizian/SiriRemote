import Foundation

/// One physical Siri press owns one ACL connection and one ATT value handle.
/// A new router process starts with no history. Never switch decoders mid-press.
final class VoiceStreamGuard {
    private let address: UInt64?
    private var verifiedHandle: UInt16?
    private var active: (connection: UInt16, attribute: UInt16)?
    private var unavailable: Set<UInt16> = []

    init(source: RemoteVoiceSource? = nil) {
        address = source?.address
        verifiedHandle = source?.handle
    }

    func revalidate(_ current: RemoteVoiceSource) throws {
        guard current.address == address else { throw VoiceSourceError.retired }
        if let handle = current.handle { try verify(handle) }
    }

    private func verify(_ handle: UInt16) throws {
        if let known = verifiedHandle, handle != known { throw VoiceSourceError.retired }
        if let active, active.connection != handle { throw VoiceSourceError.conflict }
        guard !unavailable.contains(handle) else { throw VoiceSourceError.retired }
        verifiedHandle = handle
    }

    func accepts(_ frame: RemoteVoiceFrame) throws -> Bool {
        guard let handle = UInt16(frame.connectionHandle.dropFirst(2), radix: 16),
              handle <= 0x0eff, frame.attributeHandle != 0 else { return false }
        if let verifiedHandle, handle != verifiedHandle { return false }
        if unavailable.contains(handle) { return false }
        if let active {
            guard active.connection == handle, active.attribute == frame.attributeHandle
            else { throw VoiceSourceError.conflict }
        } else {
            // A capture usually begins after LE connection establishment. In
            // that case the live registry has already established uniqueness.
            active = (handle, frame.attributeHandle)
        }
        return true
    }

    /// PacketLogger HCI events. Clear any unfinished L2CAP PDU on a handle
    /// lifetime boundary, including a disconnect followed by numerical reuse.
    func boundary(_ bytes: [UInt8]) throws -> UInt16? {
        guard bytes.count >= 2, Int(bytes[1]) + 2 == bytes.count else { return nil }
        if bytes[0] == 0x05, bytes.count == 6, bytes[2] == 0 { // Disconnection Complete
            let h = UInt16(bytes[3]) | UInt16(bytes[4] & 0x0f) << 8
            if h == verifiedHandle || h == active?.connection { throw VoiceSourceError.retired }
            unavailable.insert(h)
            return h
        }
        // LE Connection Complete or LE Enhanced Connection Complete v1/v2.
        guard bytes[0] == 0x3e, bytes.count >= 14,
              [0x01, 0x0a, 0x29].contains(bytes[2]), bytes[3] == 0 else { return nil }
        let h = UInt16(bytes[4]) | UInt16(bytes[5] & 0x0f) << 8
        if h == active?.connection { throw VoiceSourceError.retired }
        if let address {
            let peer = bytes[8..<14].reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            if address == peer {
                try verify(h)
            } else {
                if verifiedHandle == h { throw VoiceSourceError.retired }
                unavailable.insert(h)
            }
        }
        return h
    }
}
