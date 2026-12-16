import Foundation

private func fail(_ message: String) -> Never {
    fputs("parser test: \(message)\n", stderr)
    exit(1)
}

private func littleEndian16(_ value: UInt16) -> [UInt8] {
    [UInt8(value & 0xFF), UInt8(value >> 8)]
}

private func bigEndian32(_ value: UInt32) -> [UInt8] {
    [UInt8(value >> 24), UInt8((value >> 16) & 0xFF),
     UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
}

private func aclPacket(handle: UInt16, packetBoundary: UInt16, data: [UInt8],
                       declaredLength: Int? = nil) -> [UInt8] {
    littleEndian16(handle | packetBoundary)
        + littleEndian16(UInt16(declaredLength ?? data.count))
        + data
}

private func pklgRecord(_ acl: [UInt8]) -> [UInt8] {
    let length = UInt32(9 + acl.count)
    return bigEndian32(length)
        + bigEndian32(1_700_000_000)
        + bigEndian32(123_456)
        + [0x03]
        + acl
}

private func testPklgSegmentationAndRecovery() throws {
    let att: [UInt8] = [
        0x1B, 0x35, 0x00,             // ATT notification + dynamic attribute handle
        0xCA, 0x5B, 0x34, 0x12,       // stream marker + sequence
        0x03, 0xB8, 0xAA, 0xBB,       // Opus length + payload
    ]
    let l2cap = littleEndian16(UInt16(att.count)) + [0x04, 0x00] + att
    let split = 8
    let first = aclPacket(handle: 0x02A2, packetBoundary: 0x2000,
                          data: Array(l2cap[..<split]))
    let continuation = aclPacket(handle: 0x02A2, packetBoundary: 0x1000,
                                 data: Array(l2cap[split...]))
    let bytes = pklgRecord(first) + pklgRecord(continuation)

    let segmented = PklgVoiceExtractor()
    var frames: [RemoteVoiceFrame] = []
    var offset = 0
    let chunkSizes = [1, 2, 5, 3, 11, 4, 7, 13]
    var chunkIndex = 0
    while offset < bytes.count {
        let size = min(chunkSizes[chunkIndex % chunkSizes.count], bytes.count - offset)
        frames.append(contentsOf: try segmented.ingest(Data(bytes[offset..<(offset + size)])))
        offset += size
        chunkIndex += 1
    }
    guard frames.count == 1, frames[0].sequence == 0x1234,
          frames[0].attributeHandle == 0x0035,
          Array(frames[0].opusPayload) == [0xB8, 0xAA, 0xBB] else {
        fail("segmented .pklg records did not reassemble exactly one voice frame")
    }

    let recovered = PklgVoiceExtractor()
    let corruptPrefix = [UInt8](repeating: 0xFF, count: 5)
    let recoveredFrames = try recovered.ingest(Data(corruptPrefix + bytes))
    guard recoveredFrames.count == 1, recoveredFrames[0].sequence == 0x1234 else {
        fail("extractor did not resynchronize after corrupt record length")
    }

    let truncated = PklgVoiceExtractor()
    let invalidACL = aclPacket(handle: 0x02A2, packetBoundary: 0x2000,
                               data: Array(l2cap.prefix(4)), declaredLength: 40)
    guard try truncated.ingest(Data(pklgRecord(invalidACL))).isEmpty else {
        fail("truncated ACL payload was accepted")
    }
}

private func testSequenceRecovery() {
    var tracker = VoiceSequenceTracker()
    guard tracker.observe(100) == .first,
          tracker.observe(101) == .next,
          tracker.observe(101) == .duplicate,
          tracker.observe(104) == .conceal(2),
          tracker.observe(200) == .discontinuity else {
        fail("sequence duplicate/gap/discontinuity policy mismatch")
    }
    var wrapping = VoiceSequenceTracker()
    guard wrapping.observe(UInt16.max) == .first,
          wrapping.observe(0) == .next else {
        fail("sequence wraparound was treated as packet loss")
    }
}

private func testVoiceSource() throws {
    typealias Interface = RemoteVoiceSource.Interface
    let address: UInt64 = 0x010203040506
    let first = Interface(id: 77, address: address, handle: nil)
    let sibling = Interface(id: 78, address: address, handle: nil)
    let peer = Interface(id: 91, address: 0x0708090a0b0c, handle: 0x2a3)
    func rejected(_ operation: () throws -> Void) {
        do { try operation(); fail("unsafe voice source accepted") }
        catch is VoiceSourceError { return }
        catch { fail("unexpected source error") }
    }
    let source = try RemoteVoiceSource.resolve(77, interfaces: [first, sibling], links: [(peer.address!, 0x2a3)])
    guard source.handle == nil, RemoteVoiceSource.address("01-02-03-04-05-06") == address,
          RemoteVoiceSource.address(Data([1, 2, 3, 4, 5, 6])) == address,
          RemoteVoiceSource.address("not-an-address") == nil else { fail("Bluetooth identity mismatch") }
    rejected { _ = try RemoteVoiceSource.resolve(91, interfaces: [first], links: []) }
    rejected { _ = try RemoteVoiceSource.resolve(77, interfaces: [first, peer], links: []) }
    rejected { _ = try RemoteVoiceSource.resolve(77, interfaces: [first], links: [(address, 2), (address, 3)]) }
    let bound = try RemoteVoiceSource.resolve(77, interfaces: [first], links: [(address, 0x2a2)])
    func voice(_ handle: UInt16, _ sequence: UInt8, attribute: UInt8 = 0x35) -> [UInt8] {
        let att: [UInt8] = [0x1b, attribute, 0, 0xca, 0x5b, sequence, 0, 3, 0xb8, 0xaa, 0xbb]
        let pdu = littleEndian16(UInt16(att.count)) + [4, 0] + att
        return pklgRecord(aclPacket(handle: handle, packetBoundary: 0x2000, data: pdu))
    }
    func event(_ payload: [UInt8]) -> [UInt8] {
        var packet = pklgRecord(payload)
        packet[12] = 0x01
        return packet
    }
    let a = voice(0x2a2, 1), b = voice(0x2a3, 2)
    let direct = PklgVoiceExtractor(stream: VoiceStreamGuard(source: bound))
    guard try direct.ingest(Data(b + a)).map(\.sequence) == [1] else { fail("foreign first frame") }
    let unknown = PklgVoiceExtractor(stream: VoiceStreamGuard(source: source))
    rejected { _ = try unknown.ingest(Data(a + b)) }
    let chunks = PklgVoiceExtractor()
    _ = try chunks.ingest(Data(a))
    rejected { _ = try chunks.ingest(Data(b)) }
    rejected { _ = try chunks.ingest(Data(voice(0x2a2, 2, attribute: 0x36))) }
    let lost = event([0x05, 0x04, 0, 0xa2, 2, 0x13])
    rejected { _ = try direct.ingest(Data(lost + a)) }
    let connect = event([0x3e, 19, 1, 0, 0xa2, 2, 0, 0, 6, 5, 4, 3, 2, 1] + [UInt8](repeating: 0, count: 7))
    let identified = PklgVoiceExtractor(stream: VoiceStreamGuard(source: source))
    guard try identified.ingest(Data(connect + b + a)).map(\.sequence) == [1] else { fail("LE peer binding") }
    rejected { _ = try identified.ingest(Data(connect + a)) }
    guard try PklgVoiceExtractor().ingest(Data(b)).count == 1 else { fail("new hold after reconnect") }
    var disguised = a
    disguised[19] = 5 // non-ATT L2CAP channel
    guard try PklgVoiceExtractor().ingest(Data(disguised)).isEmpty else { fail("unrelated L2CAP channel") }

    // Exercise the actual decoder without a ring, hardware or system output.
    if CommandLine.arguments.count == 2 {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (bytes, succeeds) in [(a + voice(0x2a2, 2), true), (a + b, false),
                                  (a + lost + a, false), (b, true)] {
            let file = dir.appendingPathComponent("sample.pklg")
            let wav = dir.appendingPathComponent(UUID().uuidString)
            try Data(bytes).write(to: file)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
            process.arguments = ["--no-ring", "--quiet", "--exit-on-eof", "--pklg", file.path, "--wav", wav.path]
            let log = Pipe()
            process.standardError = log
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            let output = String(decoding: log.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard (process.terminationStatus == 0) == succeeds,
                  FileManager.default.fileExists(atPath: wav.path) == succeeds,
                  succeeds || output.contains("conflicting voice") || output.contains("connection changed")
            else { fail("offline router isolation regression: \(output)") }
        }
    }
    print("PASS verified target, ambiguous sources, split reads, disconnect/reuse and fresh session")
}

@main
enum VoiceFrameParserTest {
    static func main() throws {
        let valid = "Jul 23 15:45:23.502  Siri Remote  0x04A2  RECV  "
            + "06 24 0E 00 0A 00 04 00 1B 35 00 CA 5B 34 12 03 B8 AA BB"
        guard let frame = VoiceFrameParser.parse(valid) else { fail("valid frame rejected") }
        guard frame.connectionHandle == "0x04A2" else { fail("dynamic handle not retained") }
        guard frame.attributeHandle == 0x0035 else { fail("ATT handle not retained") }
        guard frame.sequence == 0x1234 else { fail("sequence decoded as \(frame.sequence)") }
        guard Array(frame.opusPayload) == [0xB8, 0xAA, 0xBB] else { fail("payload mismatch") }

        let alternateHandle = valid.replacingOccurrences(of: "1B 35 00", with: "1B 36 00")
        guard let alternateFrame = VoiceFrameParser.parse(alternateHandle)
        else { fail("firmware-dependent ATT handle rejected") }
        guard alternateFrame.sequence == 0x1234 else { fail("alternate-handle sequence mismatch") }
        guard Array(alternateFrame.opusPayload) == [0xB8, 0xAA, 0xBB]
        else { fail("alternate-handle payload mismatch") }

        guard VoiceFrameParser.parse(valid.replacingOccurrences(of: "RECV", with: "SEND")) == nil
        else { fail("SEND packet accepted") }
        let dynamicATT = valid.replacingOccurrences(of: "1B 35 00", with: "1B 37 00")
        guard let dynamicFrame = VoiceFrameParser.parse(dynamicATT),
              dynamicFrame.attributeHandle == 0x0037 else {
            fail("structurally valid dynamic ATT handle rejected")
        }
        guard VoiceFrameParser.parse(String(valid.dropLast(3))) == nil
        else { fail("truncated packet accepted") }
        guard VoiceFrameParser.parse(valid.replacingOccurrences(of: "B8 AA BB", with: "78 AA BB")) == nil
        else { fail("wrong Opus TOC accepted") }
        let alternateHeader = valid.replacingOccurrences(of: "CA 5B", with: "21 7E")
        guard let alternateHeaderFrame = VoiceFrameParser.parse(alternateHeader),
              alternateHeaderFrame.sequence == 0x1234 else {
            fail("firmware/session-specific A2854 header was incorrectly rejected")
        }

        try testPklgSegmentationAndRecovery()
        try testVoiceSource()
        testSequenceRecovery()

        print("parser test: PASS")
    }
}
