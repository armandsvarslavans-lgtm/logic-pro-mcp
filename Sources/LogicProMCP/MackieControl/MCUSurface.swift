import CoreMIDI
import Foundation

/// A virtual Mackie Control surface: one MIDI port pair that Logic Pro connects to as a
/// "Mackie Control". Logic then reports names, values, LEDs and fader positions back, which
/// gives every command a readback without touching the screen.
///
/// Kept apart from MIDIEngine on purpose: that engine copies its output to every virtual
/// source, and surface messages must never reach Logic as ordinary MIDI input.
actor MCUSurface {
    static let portName = "LogicProMCP Mackie"

    private var client: MIDIClientRef = 0
    private var source: MIDIEndpointRef = 0
    private var destination: MIDIEndpointRef = 0
    private var running = false
    private var parser = MIDIByteParser()
    private(set) var state = MCUSurfaceState()
    private var reader: Task<Void, Never>?

    private let inbound: AsyncStream<[UInt8]>
    private let inboundContinuation: AsyncStream<[UInt8]>.Continuation

    init() {
        let (stream, continuation) = AsyncStream<[UInt8]>.makeStream()
        inbound = stream
        inboundContinuation = continuation
    }

    func start() throws {
        guard !running else { return }
        let name = Self.portName as CFString
        var status = MIDIClientCreateWithBlock(name, &client) { @Sendable _ in }
        guard status == noErr else { throw MIDIEngineError.clientCreationFailed(status) }
        status = MIDISourceCreate(client, name, &source)
        guard status == noErr else { throw MIDIEngineError.sourceCreationFailed(status) }
        let continuation = inboundContinuation
        status = MIDIDestinationCreateWithBlock(client, name, &destination) { @Sendable list, _ in
            // Yield in arrival order; one reader applies them, so SysEx pieces stay in sequence.
            continuation.yield(MCUSurface.bytes(of: list))
        }
        guard status == noErr else { throw MIDIEngineError.destinationCreationFailed(status) }
        running = true
        let stream = inbound
        reader = Task { [weak self] in
            for await chunk in stream {
                await self?.receive(chunk)
            }
        }
        // No unasked announcement: Logic queries the port itself and reconnects the Mackie Control it
        // already has for this port name, so announcing would only invite it to install another one.
        Log.info("Mackie Control surface ports created: \(Self.portName)", subsystem: "mcu")
    }

    func stop() {
        guard running else { return }
        reader?.cancel()
        inboundContinuation.finish()
        if source != 0 { MIDIEndpointDispose(source) }
        if destination != 0 { MIDIEndpointDispose(destination) }
        if client != 0 { MIDIClientDispose(client) }
        source = 0
        destination = 0
        client = 0
        running = false
    }

    var isRunning: Bool { running }

    private func receive(_ bytes: [UInt8]) {
        for message in parser.feed(bytes) {
            if let reply = state.apply(message) {
                send(reply)
            }
        }
    }

    // MARK: Sending

    @discardableResult
    func send(_ bytes: [UInt8]) -> Bool {
        guard running, source != 0, !bytes.isEmpty else { return false }
        let size = MemoryLayout<MIDIPacketList>.size + bytes.count + 16
        let storage = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<MIDIPacketList>.alignment)
        defer { storage.deallocate() }
        let list = storage.bindMemory(to: MIDIPacketList.self, capacity: 1)
        let packet = MIDIPacketListInit(list)
        let added = bytes.withUnsafeBufferPointer { buffer in
            MIDIPacketListAdd(list, size, packet, 0, bytes.count, buffer.baseAddress!)
        }
        guard Int(bitPattern: added) != 0 else { return false }
        return MIDIReceived(source, list) == noErr
    }

    /// A button press and release, as a finger on the surface would make it.
    func press(_ note: UInt8) async {
        send(MCU.press(note))
        try? await Task.sleep(for: .milliseconds(30))
        send(MCU.release(note))
    }

    func turn(strip: Int, ticks: Int) {
        send(MCU.vpot(strip: strip, ticks: ticks))
    }

    /// Touch, move and release a fader, so Logic treats it like a hand on a motor fader.
    func moveFader(strip: Int, to value: Double) async {
        let touch = MCU.faderTouchBase + UInt8(clamping: strip)
        send(MCU.press(touch))
        try? await Task.sleep(for: .milliseconds(20))
        send(MCU.fader(strip: strip, value: value))
        try? await Task.sleep(for: .milliseconds(60))
        send(MCU.release(touch))
    }

    /// Wait until `condition` holds on what Logic has sent, or the time runs out.
    func waitFor(_ timeout: Duration, _ condition: @Sendable (MCUSurfaceState) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition(state) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition(state)
    }

    /// Wait for the display to change, then for it to stop changing (Logic writes it in pieces).
    func waitForDisplay(after revision: Int, timeout: Duration = .milliseconds(600)) async -> Bool {
        let changed = await waitFor(timeout) { $0.lcdRevision != revision }
        var last = state.lcdRevision
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(40))
            if state.lcdRevision == last { break }
            last = state.lcdRevision
        }
        return changed
    }

    /// Wait until display row `row` differs from `old`, then until it stops changing. Logic writes a
    /// change in several messages, often the other row first, so waiting for any write is not enough.
    func waitForRow(_ row: Int, changedFrom old: String, timeout: Duration = .milliseconds(800)) async -> Bool {
        let changed = await waitFor(timeout) { $0.row(row) != old }
        var last = state.row(row)
        for _ in 0..<8 {
            try? await Task.sleep(for: .milliseconds(50))
            if state.row(row) == last { break }
            last = state.row(row)
        }
        return changed
    }

    // MARK: Packet bytes

    /// All bytes of a packet list. Reads each packet through its pointer: copying a MIDIPacket
    /// keeps only its first 256 bytes, and Logic's display messages can be longer.
    nonisolated static func bytes(of list: UnsafePointer<MIDIPacketList>) -> [UInt8] {
        let lengthOffset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.length) ?? 8
        let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data) ?? 10
        var out: [UInt8] = []
        for packet in list.unsafeSequence() {
            let raw = UnsafeRawPointer(packet)
            let length = Int(raw.loadUnaligned(fromByteOffset: lengthOffset, as: UInt16.self))
            out.append(contentsOf: UnsafeRawBufferPointer(start: raw.advanced(by: dataOffset), count: length))
        }
        return out
    }
}
