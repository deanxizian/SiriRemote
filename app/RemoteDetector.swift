//
//  RemoteDetector.swift
//  SiriRemote (HyperVibe-derived HID discovery)
//
//  Detects Siri Remote via IOKit HID
//

import Foundation
import IOKit
import IOKit.hid
import os

private let runtimeLogger = Logger(subsystem: "com.deanxi.siriremote", category: "runtime")

/// Record diagnostics through the unified logging system without synchronous file IO.
func rmDebug(_ msg: String) {
    runtimeLogger.debug("\(msg, privacy: .public)")
}

enum RemoteDeviceEvent {
    case added(physicalID: String)
    case removed(IOHIDDevice, remainingInterfaceCount: Int)
    case reset

    var isConnected: Bool {
        switch self {
        case .added: return true
        case let .removed(_, remainingInterfaceCount): return remainingInterfaceCount > 0
        case .reset: return false
        }
    }
}

/// A2854 exposes seven IOHID interfaces. They share serial/address, while their LocationID values
/// differ only in the low interface byte. The registry parent is a final fallback for unusual
/// firmware that omits all three public properties.
func a2854PhysicalIdentity(_ device: IOHIDDevice) -> String {
    if let reported = remoteIdentity(property: { IOHIDDeviceGetProperty(device, $0) }) {
        return reported
    }
    let service = IOHIDDeviceGetService(device)
    var parent: io_registry_entry_t = 0
    if service != 0,
       IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS {
        defer { IOObjectRelease(parent) }
        var registryID: UInt64 = 0
        if IORegistryEntryGetRegistryEntryID(parent, &registryID) == KERN_SUCCESS {
            return "registry-parent:\(registryID)"
        }
    }
    return "registry-entry:\(IORegistryEntryGetRegistryEntryIDValue(service))"
}

func remoteIdentity(property: (CFString) -> Any?) -> String? {
    if let serial = property(kIOHIDSerialNumberKey as CFString) as? String, !serial.isEmpty {
        return "serial:\(serial.lowercased())"
    }
    if let address = property("DeviceAddress" as CFString) as? String, !address.isEmpty {
        return "address:\(address.lowercased())"
    }
    if let location = property(kIOHIDLocationIDKey as CFString) as? NSNumber,
       location.uint64Value != 0 {
        return "location-family:\(location.uint64Value & ~UInt64(0xFF))"
    }
    return nil
}

private func IORegistryEntryGetRegistryEntryIDValue(_ service: io_registry_entry_t) -> UInt64 {
    guard service != 0 else { return 0 }
    var value: UInt64 = 0
    _ = IORegistryEntryGetRegistryEntryID(service, &value)
    return value
}

@MainActor
final class RemoteDetector {
    private var manager: IOHIDManager?
    private let openInterface: (IOHIDDevice) -> Bool
    private let deviceCallback: (RemoteDeviceEvent) -> Void
    private var ignoredInterfaces: Set<IOHIDDevice> = []
    private var interfaceRegistry = RemoteInterfaceRegistry<IOHIDDevice>()
    private var selectedPhysicalRemoteID: String?
    var onSecondRemoteIgnoredChanged: ((Bool) -> Void)?
    
    private let appleVendorID: Int = 0x004C
    
    private let supportedProductID = 0x0315
    
    init(openInterface: @escaping (IOHIDDevice) -> Bool,
         deviceCallback: @escaping (RemoteDeviceEvent) -> Void) {
        self.openInterface = openInterface
        self.deviceCallback = deviceCallback
    }
    
    func startDetection() {
        guard manager == nil,
              IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        else { return }
        // Discovery must survive an unsupported sibling. The input handler owns each
        // device's open, scheduling and close, including shared-access fallback.
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOHIDManagerOptions.independentDevices.rawValue)
        guard let manager = manager else {
            rmDebug("⚠️ IOHIDManagerCreate returned nil")
            return
        }

        // A2854 exposes several independent HID-over-GATT interfaces. Per-interface matching keeps
        // all of them visible while still enforcing the exact Apple VID/PID product boundary.
        let matchingDicts: [[String: Any]] = [
            [kIOHIDVendorIDKey: appleVendorID, kIOHIDProductIDKey: supportedProductID,
             kIOHIDPrimaryUsagePageKey: 0x0C],
            [kIOHIDVendorIDKey: appleVendorID, kIOHIDProductIDKey: supportedProductID,
             kIOHIDPrimaryUsagePageKey: 0x0D],
            [kIOHIDVendorIDKey: appleVendorID, kIOHIDProductIDKey: supportedProductID,
             kIOHIDPrimaryUsagePageKey: 0xFF00],
            [kIOHIDVendorIDKey: appleVendorID, kIOHIDProductIDKey: supportedProductID,
             kIOHIDPrimaryUsagePageKey: 0x01],
            [kIOHIDVendorIDKey: appleVendorID, kIOHIDProductIDKey: supportedProductID,
             kIOHIDPrimaryUsagePageKey: 0x20],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matchingDicts as CFArray)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, deviceAddedCallback, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, deviceRemovedCallback, context)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.manager === manager else { return }
            self.enumerateAllDevices()
        }
    }
    
    func stopDetection() {
        if let manager = manager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
            self.manager = nil
        }
        interfaceRegistry.removeAll()
        selectedPhysicalRemoteID = nil
        ignoredInterfaces.removeAll()
        onSecondRemoteIgnoredChanged?(false)
        deviceCallback(.reset)
    }
    
    private func enumerateAllDevices() {
        guard let manager = manager,
              let deviceSet = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else {
            rmDebug("🛰 IOHIDManagerCopyDevices returned nil/empty (TCC block or matching mismatch)")
            return
        }
        rmDebug("🛰 enumeration found \(deviceSet.count) HID device(s) matching filter")
        for device in deviceSet { handleDeviceAdded(device) }
    }

    private func isSiriRemote(_ device: IOHIDDevice) -> Bool {
        guard let vendorID = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int,
              vendorID == appleVendorID else { return false }
        
        return IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int
            == supportedProductID
    }

    func handleDeviceAdded(_ device: IOHIDDevice) {
        guard let manager, isSiriRemote(device) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.manager === manager,
                  !self.interfaceRegistry.interfaces.contains(device) else { return }
            let physicalID = a2854PhysicalIdentity(device)
            if let selected = self.selectedPhysicalRemoteID, selected != physicalID {
                if self.ignoredInterfaces.insert(device).inserted && self.ignoredInterfaces.count == 1 {
                    self.onSecondRemoteIgnoredChanged?(true)
                }
                return
            }
            // Failed opens must neither claim the only remote slot nor advertise a connection.
            guard self.openInterface(device) else { return }
            self.selectedPhysicalRemoteID = physicalID
            self.interfaceRegistry.add(device)
            self.deviceCallback(.added(physicalID: physicalID))
        }
    }

    func handleDeviceRemoved(_ device: IOHIDDevice) {
        // Properties can already have disappeared by the time a removal arrives.
        guard let manager else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.manager === manager else { return }
            if self.ignoredInterfaces.remove(device) != nil {
                if self.ignoredInterfaces.isEmpty { self.onSecondRemoteIgnoredChanged?(false) }
                return
            }
            guard self.interfaceRegistry.remove(device) else { return }
            let remaining = self.interfaceRegistry.count
            self.deviceCallback(.removed(device, remainingInterfaceCount: remaining))
            if remaining == 0 {
                self.selectedPhysicalRemoteID = nil
                self.ignoredInterfaces.removeAll()
                self.onSecondRemoteIgnoredChanged?(false)
            }
        }
    }
}

// C callbacks
private func deviceAddedCallback(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    device: IOHIDDevice
) {
    guard result == kIOReturnSuccess, let context else { return }
    // The manager is scheduled exclusively on CFRunLoopGetMain().
    MainActor.assumeIsolated {
        let detector = Unmanaged<RemoteDetector>.fromOpaque(context).takeUnretainedValue()
        detector.handleDeviceAdded(device)
    }
}

private func deviceRemovedCallback(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    device: IOHIDDevice
) {
    guard let context = context else { return }
    // The manager is scheduled exclusively on CFRunLoopGetMain().
    MainActor.assumeIsolated {
        let detector = Unmanaged<RemoteDetector>.fromOpaque(context).takeUnretainedValue()
        detector.handleDeviceRemoved(device)
    }
}
