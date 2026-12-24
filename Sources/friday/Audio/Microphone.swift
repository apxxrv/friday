import AVFoundation
import Accelerate
import AudioToolbox
import CoreAudio
import FridayCore
import Synchronization
import os

private let log = Logger(subsystem: "com.friday.app", category: "mic")

/// Mic capture through the HAL output unit. The unit keeps running between dictations
/// so `start()` can hand over the last 300 ms, and it is rebuilt from scratch on any
/// device or sample-rate change instead of trusting a stale format.
final class Microphone: @unchecked Sendable {
    /// Owns every mutable property below; the real-time thread only touches `NativeRing`.
    private let queue = DispatchQueue(label: "com.friday.mic", qos: .userInteractive)
    private let ring = NativeRing(capacity: 1 << 17)
    private var unit: CaptureUnit?
    private var converter: AVAudioConverter?
    private var nativeFormat: AVAudioFormat?
    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(Audio.sampleRate), channels: 1, interleaved: false)!
    private var history: [Float] = []
    private var continuation: AsyncStream<[Float]>.Continuation?
    /// Names the open stream, so a late stop from one dictation cannot end the next one's.
    private var streamID = 0
    private var drainTimer: DispatchSourceTimer?
    private var rebuildPending = false
    private var rebuildForced = false
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var scratch = [Float](repeating: 0, count: 1 << 15)
    private let onLevel: @MainActor @Sendable (Float) -> Void
    /// Loudest chunk since the last publish, so a throttled meter still shows short peaks.
    private var levelPeak: Float = 0
    private var levelSentAt = ContinuousClock.now

    private static let prerollSamples = Audio.sampleRate * 3 / 10

    /// `onLevel` receives the input level (RMS, 0...1) on the main actor, at most 30 times
    /// a second and only while a dictation is capturing.
    init(onLevel: @escaping @MainActor @Sendable (Float) -> Void) {
        self.onLevel = onLevel
    }

    /// Starts capture so the ring is warm before the first key-down.
    func warm() async {
        await onQueue { self.warmLocked() }
    }

    /// The stream opens with the ring's last 300 ms, so the first syllable after key-down is not clipped.
    func start() async -> (id: Int, audio: AsyncStream<[Float]>) {
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        let id = await onQueue {
            self.warmLocked()
            self.drain()
            self.finishStream()
            if !self.history.isEmpty { continuation.yield(self.history) }
            self.continuation = continuation
            self.streamID += 1
            return self.streamID
        }
        return (id, stream)
    }

    /// Ends stream `id` after its final samples are delivered; does nothing if a newer one has replaced it.
    func stop(_ id: Int) async {
        await onQueue {
            guard id == self.streamID else { return }
            self.drain()
            self.finishStream()
        }
    }

    static func requestPermission() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    // MARK: - Queue-confined

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in queue.async { done.resume(returning: work()) } }
    }

    private func warmLocked() {
        if listeners.isEmpty { addListeners() }
        if drainTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.drain() }
            timer.resume()
            drainTimer = timer
        }
        if unit == nil { build() }
    }

    private func finishStream() {
        continuation?.finish()
        continuation = nil
    }

    private func build() {
        guard let (device, builtIn) = Self.chooseDevice() else {
            log.error("no input device")
            return
        }
        do {
            let unit = try CaptureUnit(device: device, ring: ring)
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: unit.sampleRate, channels: 1, interleaved: false),
                let converter = AVAudioConverter(from: format, to: outputFormat)
            else { throw CaptureError.status(kAudioFormatUnsupportedDataFormatError) }
            nativeFormat = format
            self.converter = converter
            self.unit = unit
            watchDevice(device)
            log.info("capturing from \(builtIn ? "built-in" : "default", privacy: .public) mic at \(Int(unit.sampleRate), privacy: .public) Hz")
        } catch {
            log.error("capture start failed: \(error.kind, privacy: .public); retrying")
            scheduleRebuild(after: .seconds(1))
        }
    }

    /// Stops the unit first so the ring's last native-rate samples resample at the old rate.
    private func teardown() {
        unit?.stop()
        unit = nil
        drain()
        converter = nil
        nativeFormat = nil
    }

    /// Bluetooth and hot-plug changes arrive as bursts of notifications; rebuild once after they settle.
    /// `force` is for changes on the device in use; system-wide changes rebuild only if the choice changed.
    private func scheduleRebuild(after delay: DispatchTimeInterval = .milliseconds(150), force: Bool = true) {
        rebuildForced = rebuildForced || force
        guard !rebuildPending else { return }
        rebuildPending = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let forced = rebuildForced
            rebuildPending = false
            rebuildForced = false
            // Unrelated devices come and go (virtual meeting devices); keep a healthy unit running.
            if !forced, let unit, let (device, _) = Self.chooseDevice(), device == unit.device,
               HAL.isAlive(device), HAL.nominalRate(device) == unit.sampleRate { return }
            teardown()
            build()
        }
    }

    /// Native-rate samples from the ring become 16 kHz, kept as pre-roll and sent to any open stream.
    private func drain() {
        guard let converter, let nativeFormat else { return }
        while true {
            let count = scratch.withUnsafeMutableBufferPointer { ring.read(into: $0) }
            guard count > 0 else { break }
            guard let input = AVAudioPCMBuffer(pcmFormat: nativeFormat, frameCapacity: AVAudioFrameCount(count))
            else { return }
            input.frameLength = AVAudioFrameCount(count)
            scratch.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: count) }
            let capacity = AVAudioFrameCount(Double(count) * outputFormat.sampleRate / nativeFormat.sampleRate) + 64
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
            nonisolated(unsafe) var supplied = false
            nonisolated(unsafe) let source = input
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                if supplied {
                    status.pointee = .noDataNow
                    return nil
                }
                supplied = true
                status.pointee = .haveData
                return source
            }
            if error != nil { log.error("resample failed") }
            let samples = Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
            guard !samples.isEmpty else { continue }
            history.append(contentsOf: samples)
            if history.count > Self.prerollSamples { history.removeFirst(history.count - Self.prerollSamples) }
            continuation?.yield(samples)
            publishLevel(of: samples)
        }
        let dropped = ring.takeDropped()
        if dropped > 0 { log.error("ring overflow dropped \(dropped, privacy: .public) samples") }
    }

    private func publishLevel(of samples: [Float]) {
        guard continuation != nil else { return }
        levelPeak = max(levelPeak, vDSP.rootMeanSquare(samples))
        let now = ContinuousClock.now
        guard now - levelSentAt >= .milliseconds(33) else { return }
        let level = levelPeak
        levelPeak = 0
        levelSentAt = now
        let onLevel = onLevel
        Task { @MainActor in onLevel(level) }
    }

    // MARK: - Device policy

    /// Always the Mac's built-in mic when it has one, whatever the default input is: a Bluetooth
    /// mic drops headphones into low-quality call mode, and other inputs vary in quality.
    /// The default input is only used on Macs without a built-in mic.
    private static func chooseDevice() -> (AudioDeviceID, builtIn: Bool)? {
        if let builtIn = HAL.inputDevices().first(where: HAL.isBuiltIn) { return (builtIn, true) }
        return HAL.defaultInput().map { ($0, false) }
    }

    private func addListeners() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            listen(system, selector)
        }
    }

    private func watchDevice(_ device: AudioDeviceID) {
        listeners.removeAll { entry in
            guard entry.0 != AudioObjectID(kAudioObjectSystemObject) else { return false }
            var address = entry.1
            AudioObjectRemovePropertyListenerBlock(entry.0, &address, queue, entry.2)
            return true
        }
        for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsAlive,
                         kAudioDevicePropertyStreamConfiguration] {
            listen(device, selector, scope: selector == kAudioDevicePropertyStreamConfiguration
                ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeGlobal)
        }
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        let force = object != AudioObjectID(kAudioObjectSystemObject)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleRebuild(force: force) }
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr {
            listeners.append((object, address, block))
        }
    }
}

enum CaptureError: Error {
    case status(OSStatus)
}

extension Error {
    /// A content-free label for logs.
    var kind: String {
        if case .status(let status)? = self as? CaptureError { return "OSStatus \(status)" }
        return String(describing: type(of: self))
    }
}

// MARK: - Real-time path

/// Single-producer, single-consumer float ring: the audio thread writes, the mic queue reads.
final class NativeRing: @unchecked Sendable {
    let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let head = Atomic<Int>(0)
    private let tail = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)

    init(capacity: Int) {
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit { storage.deallocate() }

    /// Real-time safe: no allocation, no locks. Overflow drops the newest audio and counts it.
    func write(_ samples: UnsafePointer<Float>, count: Int) {
        let h = head.load(ordering: .relaxed)
        let t = tail.load(ordering: .acquiring)
        guard count <= capacity - (h - t) else {
            dropped.add(count, ordering: .relaxed)
            return
        }
        let start = h % capacity
        let first = min(count, capacity - start)
        (storage + start).update(from: samples, count: first)
        if first < count { storage.update(from: samples + first, count: count - first) }
        head.store(h + count, ordering: .releasing)
    }

    func read(into buffer: UnsafeMutableBufferPointer<Float>) -> Int {
        let t = tail.load(ordering: .relaxed)
        let h = head.load(ordering: .acquiring)
        let count = min(h - t, buffer.count)
        guard count > 0, let base = buffer.baseAddress else { return 0 }
        let start = t % capacity
        let first = min(count, capacity - start)
        base.update(from: storage + start, count: first)
        if first < count { (base + first).update(from: storage, count: count - first) }
        tail.store(t + count, ordering: .releasing)
        return count
    }

    func takeDropped() -> Int {
        dropped.exchange(0, ordering: .relaxed)
    }
}

/// Everything the render callback needs, in memory that does not move or count references.
private struct RenderContext {
    var unit: AudioUnit
    var buffer: UnsafeMutablePointer<Float>
    var capacity: UInt32
    var ring: Unmanaged<NativeRing>
}

/// One running AUHAL instance bound to one device. Dispose and build a new one on change.
private final class CaptureUnit {
    let device: AudioDeviceID
    let sampleRate: Double
    private let unit: AudioUnit
    private let context: UnsafeMutablePointer<RenderContext>
    private let ring: NativeRing

    /// A C callback with no captures and no actor isolation, so Swift 6 inserts no
    /// isolation check that would trap on the audio thread.
    private static let renderInput: AURenderCallback = { refCon, flags, timestamp, bus, frames, _ in
        let context = refCon.assumingMemoryBound(to: RenderContext.self)
        guard frames <= context.pointee.capacity else { return noErr }
        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4,
                                  mData: UnsafeMutableRawPointer(context.pointee.buffer)))
        let status = AudioUnitRender(context.pointee.unit, flags, timestamp, bus, frames, &list)
        guard status == noErr else { return status }
        context.pointee.ring._withUnsafeGuaranteedRef { $0.write(context.pointee.buffer, count: Int(frames)) }
        return noErr
    }

    init(device: AudioDeviceID, ring: NativeRing) throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw CaptureError.status(kAudioUnitErr_InvalidElement)
        }
        var created: AudioUnit?
        try check(AudioComponentInstanceNew(component, &created))
        guard let unit = created else { throw CaptureError.status(kAudioUnitErr_Uninitialized) }
        var context: UnsafeMutablePointer<RenderContext>?
        var cleanup = true
        defer {
            if cleanup {
                AudioComponentInstanceDispose(unit)
                context?.pointee.buffer.deallocate()
                context?.deallocate()
            }
        }

        var on: UInt32 = 1, off: UInt32 = 0, current = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, 4))
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, 4))
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &current, UInt32(MemoryLayout<AudioDeviceID>.size)))

        // The device side of the input element; AUHAL converts channels but never the rate.
        var hardware = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size))
        guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0 else {
            throw CaptureError.status(kAudioUnitErr_FormatNotSupported)
        }

        var client = AudioStreamBasicDescription(
            mSampleRate: hardware.mSampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32,
            mReserved: 0)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, size))

        var maxFrames: UInt32 = 0
        size = 4
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                       &maxFrames, &size))
        let capacity = max(maxFrames, 4096)
        let ready = UnsafeMutablePointer<RenderContext>.allocate(capacity: 1)
        ready.initialize(to: RenderContext(
            unit: unit, buffer: .allocate(capacity: Int(capacity)), capacity: capacity,
            ring: Unmanaged.passUnretained(ring)))
        context = ready

        var callback = AURenderCallbackStruct(inputProc: Self.renderInput, inputProcRefCon: UnsafeMutableRawPointer(ready))
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
        try check(AudioUnitInitialize(unit))
        try check(AudioOutputUnitStart(unit))

        cleanup = false
        self.device = device
        self.ring = ring
        self.unit = unit
        self.context = ready
        sampleRate = hardware.mSampleRate
    }

    /// Synchronous: no callback runs after `AudioOutputUnitStop` returns.
    func stop() {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        context.pointee.buffer.deallocate()
        context.deallocate()
    }
}

private func check(_ status: OSStatus) throws {
    guard status == noErr else { throw CaptureError.status(status) }
}

// MARK: - HAL reads (never names or UIDs)

private enum HAL {
    static func defaultInput() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, &id),
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    static func inputDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size).filter(hasInput)
    }

    static func isBuiltIn(_ device: AudioDeviceID) -> Bool {
        var transport: UInt32 = 0
        return read(device, kAudioDevicePropertyTransportType, &transport) && transport == kAudioDeviceTransportTypeBuiltIn
    }

    static func isAlive(_ device: AudioDeviceID) -> Bool {
        var alive: UInt32 = 0
        return read(device, kAudioDevicePropertyDeviceIsAlive, &alive) && alive != 0
    }

    static func nominalRate(_ device: AudioDeviceID) -> Double? {
        var rate: Float64 = 0
        return read(device, kAudioDevicePropertyNominalSampleRate, &rate) ? rate : nil
    }

    private static func hasInput(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                 mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func read<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                _ value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr
    }
}
