import Foundation
import IOKit
import IOKit.hid

enum VoiceSourceError: Error, CustomStringConvertible {
    case missing, ambiguous, conflict, retired
    var description: String {
        switch self {
        case .missing: return "selected A2854 interface is unavailable"
        case .ambiguous: return "ambiguous A2854 source"
        case .conflict: return "conflicting voice streams in one session"
        case .retired: return "voice connection changed during capture"
        }
    }
}

/// The only identifier passed on the command line is a short-lived registry ID.
/// The address stays in the router and is never logged or persisted.
struct RemoteVoiceSource: Equatable {
    let serviceID: UInt64
    let address: UInt64
    let handle: UInt16?

    struct Interface {
        let id: UInt64
        let address: UInt64?
        let handle: UInt16?
    }

    static func address(_ value: Any?) -> UInt64? {
        let result: UInt64?
        if let text = value as? String {
            let compact = text.filter { $0 != "-" && $0 != ":" }
            guard compact.count == 12, compact.allSatisfy(\.isHexDigit) else { return nil }
            result = UInt64(compact, radix: 16)
        } else if let bytes = value as? Data, bytes.count == 6 {
            result = bytes.reduce(0) { ($0 << 8) | UInt64($1) }
        } else { return nil }
        guard let result, result != 0, result != 0xffff_ffff_ffff else { return nil }
        return result
    }

    static func resolve(_ id: UInt64, interfaces: [Interface],
                        links: [(UInt64, UInt16)]) throws -> Self {
        guard id != 0, let address = interfaces.first(where: { $0.id == id })?.address
        else { throw VoiceSourceError.missing }
        guard interfaces.allSatisfy({ $0.address == address }) else { throw VoiceSourceError.ambiguous }
        let handles = Set(interfaces.compactMap(\.handle) + links.filter { $0.0 == address }.map(\.1))
        guard handles.count <= 1 else { throw VoiceSourceError.ambiguous }
        return Self(serviceID: id, address: address, handle: handles.first)
    }

    private static func visit(_ name: String, properties: [String: Int]? = nil,
                              _ body: (io_service_t) -> Void) -> Bool {
        guard let query = IOServiceMatching(name) else { return false }
        if let properties { (query as NSMutableDictionary)[kIOPropertyMatchKey] = properties }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, query, &iterator) == KERN_SUCCESS
        else { return false }
        defer { IOObjectRelease(iterator) }
        while true {
            let entry = IOIteratorNext(iterator)
            if entry == 0 { break }
            body(entry)
            IOObjectRelease(entry)
        }
        return IOIteratorIsValid(iterator) != 0
    }

    static func lookup(_ id: UInt64) throws -> Self {
        func property(_ entry: io_service_t, _ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, nil, 0)?.takeRetainedValue()
        }
        func connection(_ entry: io_service_t) -> UInt16? {
            guard let n = property(entry, "ConnectionHandle") as? Int,
                  (0...0x0eff).contains(n) else { return nil }
            return UInt16(n)
        }

        var interfaces: [Interface] = []
        let ok = visit(kIOHIDDeviceKey, properties: [kIOHIDVendorIDKey: 0x004c, kIOHIDProductIDKey: 0x0315]) { entry in
            var serviceID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(entry, &serviceID) == KERN_SUCCESS else { return }
            let address = address(property(entry, "DeviceAddress"))
                ?? address(property(entry, kIOHIDSerialNumberKey))
            interfaces.append(Interface(id: serviceID, address: address, handle: connection(entry)))
        }
        guard ok else { throw VoiceSourceError.missing }
        // LE services do not always publish an HCI handle. Never borrow an
        // unrelated Bluetooth connection merely because it is the only one.
        var links: [(UInt64, UInt16)] = []
        let valid = visit("IOBluetoothDevice") { entry in
            if let a = address(property(entry, "BTAddress")), let h = connection(entry) {
                links.append((a, h))
            }
        }
        return try resolve(id, interfaces: interfaces, links: valid ? links : [])
    }
}
