import AVFoundation
import CoreAudio
import FluidAudio

/// One side of a meeting on disk: 16 kHz mono, kept in step with the clock.
final class MeetingTrack: @unchecked Sendable {
    static let rate = 16_000

    private let queue = DispatchQueue(label: "splash.meeting.track")
    private let started: TimeInterval
    private var file: AVAudioFile?
    private var written = 0
    private var last: TimeInterval

    init(url: URL, started: TimeInterval) throws {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.rate,
                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16]
        // CAF stays readable when the app ends without closing it.
        file = try AVAudioFile(forWriting: url, settings: settings)
        self.started = started
        last = started
    }

    /// Seconds since the last samples came.
    var quiet: TimeInterval { queue.sync { ProcessInfo.processInfo.systemUptime - last } }

    func write(_ samples: [Float]) {
        let now = ProcessInfo.processInfo.systemUptime
        queue.async { [self] in
            last = now
            // A gap, as a change of device leaves, becomes silence, so that both tracks keep one time.
            let gap = Int((now - started) * Double(Self.rate)) - written - samples.count
            if gap > Self.rate / 5 { pad(gap) }
            append(samples)
        }
    }

    /// Fills up to now and closes the file.
    func close() {
        queue.sync {
            let gap = Int((ProcessInfo.processInfo.systemUptime - started) * Double(Self.rate)) - written
            if gap > 0 { pad(gap) }
            file = nil
        }
    }

    private func pad(_ count: Int) {
        var left = count
        while left > 0 {
            let part = min(left, Self.rate)
            append([Float](repeating: 0, count: part))
            left -= part
        }
    }

    private func append(_ samples: [Float]) {
        guard let file, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try? file.write(from: buffer)
        written += samples.count
    }
}

/// What the Mac plays, through a Core Audio process tap. It does not depend on the output device.
private final class SystemTap {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "splash.meeting.tap")

    init(into track: MeetingTrack) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted
        do {
            try Self.check(AudioHardwareCreateProcessTap(description, &tap))
            var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var stream = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &stream))
            guard let format = AVAudioFormat(streamDescription: &stream) else {
                throw VoiceFailure(errorDescription: "The computer audio has a format that Splash can’t read.")
            }
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Splash Meeting",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                                   kAudioSubTapDriftCompensationKey: true]],
            ]
            try Self.check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device))
            let converter = AudioConverter()
            try Self.check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, _, _, _ in
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
                      let samples = try? converter.resampleBuffer(buffer) else { return }
                track.write(samples)
            })
            try Self.check(AudioDeviceStart(device, proc))
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let proc {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
        }
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        proc = nil
        device = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else {
            throw VoiceFailure(errorDescription: "Splash can’t record the computer audio (error \(status)).")
        }
    }
}

/// Records the microphone and the computer audio into two files until stopped.
@MainActor final class MeetingRecorder {
    private let mic: MeetingTrack
    private let system: MeetingTrack
    private var engine: AVAudioEngine?
    private var tap: SystemTap?
    private var observer: (any NSObjectProtocol)?
    private var listener: AudioObjectPropertyListenerBlock?
    private var watch: Task<Void, Never>?
    private var restarting: Task<Void, Never>?
    /// Why a side of the meeting is not recorded now.
    private(set) var problem: String?
    var changed: () -> Void = {}

    private static let devices = [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice]

    init(folder: URL) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw VoiceFailure(errorDescription: "Allow Splash in System Settings › Privacy & Security › Microphone.")
        }
        let started = ProcessInfo.processInfo.systemUptime
        mic = try MeetingTrack(url: folder.appending(path: Meeting.micFile), started: started)
        system = try MeetingTrack(url: folder.appending(path: Meeting.systemFile), started: started)
        connect()
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.reconnect() }
        }
        self.listener = listener
        for selector in Self.devices {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        }
        // A device can also stop without a word.
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                if mic.quiet > 3 { reconnect() }
            }
        }
    }

    private nonisolated static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    /// Once the devices have settled.
    private func reconnect() {
        restarting?.cancel()
        restarting = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.disconnect()
            self?.connect()
        }
    }

    private func connect() {
        var problems: [String] = []
        do {
            let engine = AVAudioEngine()
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw VoiceFailure(errorDescription: "This Mac has no microphone to listen with.")
            }
            Self.capture(engine.inputNode, into: mic)
            try engine.start()
            observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                              queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reconnect() }
            }
            self.engine = engine
        } catch {
            problems.append(error.localizedDescription)
        }
        do {
            tap = try SystemTap(into: system)
        } catch {
            problems.append(error.localizedDescription)
        }
        problem = problems.isEmpty ? nil : problems.joined(separator: " ")
        changed()
    }

    /// Outside the main actor: the tap runs on the audio's thread.
    private nonisolated static func capture(_ node: AVAudioNode, into track: MeetingTrack) {
        let converter = AudioConverter()
        node.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            if let samples = try? converter.resampleBuffer(buffer) { track.write(samples) }
        }
    }

    private func disconnect() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        tap?.stop()
        tap = nil
    }

    func stop() {
        watch?.cancel()
        restarting?.cancel()
        if let listener {
            for selector in Self.devices {
                var address = Self.address(selector)
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
            }
        }
        listener = nil
        disconnect()
        mic.close()
        system.close()
    }
}
