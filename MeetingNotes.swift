import AppKit
import AVFoundation
import CoreAudio
import CoreMedia
import ScreenCaptureKit
import SwiftUI

enum CaptureError: LocalizedError {
    case microphone, audioFormat, emptyTrack

    var errorDescription: String? {
        switch self {
        case .microphone: return "Allow microphone access in System Settings and try again."
        case .audioFormat: return "The capture service returned an unsupported audio format."
        case .emptyTrack: return "No audio was saved. Check the meeting source and microphone."
        }
    }
}

final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    private let queue = DispatchQueue(label: "meeting-notes.audio")
    private let folder: URL
    private var stream: SCStream?
    private var outputTap: SystemOutputTap?
    private var microphoneEngine: AVAudioEngine?
    private var files: [SCStreamOutputType: AVAudioFile] = [:]
    private var failures: [SCStreamOutputType: Error] = [:]
    private var writtenFrames: [SCStreamOutputType: UInt64] = [:]
    var onCaptureProblem: ((String) -> Void)?
    private var helperFile: AVAudioFile?
    private var helperFrames = 0
    private var helperFolder: URL?
    private var lastMeterUpdate: [SCStreamOutputType: TimeInterval] = [:]
    var onAudioLevel: ((Bool, Double) -> Void)?
    var onQuestionAudio: ((URL) -> Void)?
    var onInterrupt: ((Error) -> Void)?

    init(folder: URL) { self.folder = folder }

    func start(filter: SCContentFilter?) async throws {
        if await AVCaptureDevice.requestAccess(for: .audio) {
            do { try startMicrophone() }
            catch { onCaptureProblem?("Microphone: \(error.localizedDescription)") }
        } else {
            onCaptureProblem?("Microphone access was denied. Meeting audio can still be recorded.")
        }

        do {
            if let filter {
                let config = SCStreamConfiguration()
                config.capturesAudio = true
                config.excludesCurrentProcessAudio = true
                config.sampleRate = 48_000
                config.channelCount = 2
                let stream = SCStream(filter: filter, configuration: config, delegate: self)
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
                try await stream.startCapture()
                self.stream = stream
            } else {
                let tap = SystemOutputTap()
                do {
                    try tap.start(queue: queue) { [weak self] buffer in
                        self?.writeAudio(buffer, type: .audio)
                    }
                    outputTap = tap
                } catch {
                    tap.stop()
                    throw error
                }
            }
        } catch {
            stopMicrophone()
            queue.sync { files.removeAll(); discardHelperChunk() }
            throw error
        }
    }

    private func startMicrophone() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw CaptureError.microphone
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            self.queue.sync { self.writeAudio(buffer, type: .microphone) }
        }
        do {
            try engine.start()
            microphoneEngine = engine
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            throw error
        }
    }

    private func stopMicrophone() {
        guard let engine = microphoneEngine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        microphoneEngine = nil
    }

    private func discardHelperChunk() {
        helperFile = nil
        helperFrames = 0
        if let helperFolder { try? FileManager.default.removeItem(at: helperFolder) }
        helperFolder = nil
    }

    private func appendHelperAudio(_ buffer: AVAudioPCMBuffer) {
        do {
            if helperFile == nil {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("mocha-helper-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                helperFolder = directory
                helperFile = try AVAudioFile(forWriting: directory.appendingPathComponent("meeting.caf"),
                                            settings: buffer.format.settings,
                                            commonFormat: buffer.format.commonFormat,
                                            interleaved: buffer.format.isInterleaved)
            }
            try helperFile?.write(from: buffer)
            helperFrames += Int(buffer.frameLength)
            if Double(helperFrames) >= buffer.format.sampleRate * 6, let directory = helperFolder {
                helperFile = nil
                helperFrames = 0
                helperFolder = nil
                onQuestionAudio?(directory)
            }
        } catch {
            discardHelperChunk()
        }
    }

    func finish(alreadyStopped: Bool) async throws {
        stopMicrophone()
        outputTap?.stop()
        outputTap = nil
        let stream = self.stream
        self.stream = nil
        var stopError: Error?
        if !alreadyStopped {
            do { try await stream?.stopCapture() }
            catch { stopError = error }
        }
        try queue.sync {
            defer { files.removeAll(); discardHelperChunk() }
            guard writtenFrames.values.contains(where: { $0 > 0 }) else {
                if let failure = failures[.audio] ?? failures[.microphone] ?? stopError { throw failure }
                throw CaptureError.emptyTrack
            }
            if let stopError {
                onCaptureProblem?("Capture stopped early: \(stopError.localizedDescription)")
            }
        }
    }

    private func reportAudioLevel(_ buffer: AVAudioPCMBuffer, type: SCStreamOutputType) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - (lastMeterUpdate[type] ?? 0) >= 0.1 else { return }
        lastMeterUpdate[type] = now

        var peak = 0.0
        for audio in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            guard let data = audio.mData else { continue }
            switch buffer.format.commonFormat {
            case .pcmFormatFloat32:
                let samples = data.assumingMemoryBound(to: Float.self)
                for index in 0..<(Int(audio.mDataByteSize) / MemoryLayout<Float>.size) {
                    peak = max(peak, abs(Double(samples[index])))
                }
            case .pcmFormatInt16:
                let samples = data.assumingMemoryBound(to: Int16.self)
                for index in 0..<(Int(audio.mDataByteSize) / MemoryLayout<Int16>.size) {
                    peak = max(peak, abs(Double(samples[index])) / 32_768)
                }
            case .pcmFormatInt32:
                let samples = data.assumingMemoryBound(to: Int32.self)
                for index in 0..<(Int(audio.mDataByteSize) / MemoryLayout<Int32>.size) {
                    peak = max(peak, abs(Double(samples[index])) / 2_147_483_648)
                }
            case .pcmFormatFloat64:
                let samples = data.assumingMemoryBound(to: Double.self)
                for index in 0..<(Int(audio.mDataByteSize) / MemoryLayout<Double>.size) {
                    peak = max(peak, abs(samples[index]))
                }
            default:
                return
            }
        }
        onAudioLevel?(type == .microphone, min(peak, 1))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onInterrupt?(error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .audio, failures[type] == nil,
              sample.isValid, sample.numSamples > 0 else { return }
        do {
            guard let description = sample.formatDescription,
                  let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description),
                  let format = AVAudioFormat(streamDescription: streamDescription),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                               frameCapacity: AVAudioFrameCount(sample.numSamples)) else {
                throw CaptureError.audioFormat
            }
            buffer.frameLength = buffer.frameCapacity
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sample, at: 0, frameCount: Int32(sample.numSamples),
                into: buffer.mutableAudioBufferList
            ) == noErr else { throw CaptureError.audioFormat }

            writeAudio(buffer, type: type)
        } catch {
            reportFailure(error, type: type)
        }
    }

    private func writeAudio(_ buffer: AVAudioPCMBuffer, type: SCStreamOutputType) {
        guard buffer.frameLength > 0 else { return }
        reportAudioLevel(buffer, type: type)
        guard failures[type] == nil else { return }
        let format = buffer.format
        do {
            if files[type] == nil {
                let name = type == .audio ? "meeting.caf" : "microphone.caf"
                files[type] = try AVAudioFile(forWriting: folder.appendingPathComponent(name),
                                              settings: format.settings,
                                              commonFormat: format.commonFormat,
                                              interleaved: format.isInterleaved)
            }
            try files[type]?.write(from: buffer)
            writtenFrames[type, default: 0] += UInt64(buffer.frameLength)
            if type == .audio { appendHelperAudio(buffer) }
        } catch {
            reportFailure(error, type: type)
        }
    }
    private func reportFailure(_ error: Error, type: SCStreamOutputType) {
        failures[type] = error
        let label = type == .audio ? "Meeting audio" : "Microphone"
        onCaptureProblem?("\(label): \(error.localizedDescription)")
    }

}

private final class SystemOutputTap {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var running = false

    func start(queue: DispatchQueue, receive: @escaping (AVAudioPCMBuffer) -> Void) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "Mocha Minutes System Output"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tapID), step: "create the audio tap")

        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var streamDescription = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &streamDescription),
                  step: "read the tap format")
        guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
            throw CaptureError.audioFormat
        }
        let configuration: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Mocha Minutes System Output",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        try check(AudioHardwareCreateAggregateDevice(configuration as CFDictionary, &deviceID),
                  step: "create the private capture device")
        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, deviceID, queue) { _, input, _, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input,
                                               deallocator: nil) else { return }
            receive(buffer)
        }, step: "connect the capture device")
        try check(AudioDeviceStart(deviceID, ioProc), step: "start system audio")
        running = true
    }

    func stop() {
        if let ioProc {
            if running { AudioDeviceStop(deviceID, ioProc) }
            AudioDeviceDestroyIOProcID(deviceID, ioProc)
            self.ioProc = nil
        }
        running = false
        if deviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(deviceID)
            deviceID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private func check(_ status: OSStatus, step: String) throws {
        guard status == noErr else {
            throw NSError(domain: "MochaMinutes.AudioTap", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Couldn’t \(step) (Core Audio error \(status)). Check system audio recording access."
            ])
        }
    }
}

private struct AudioSignal {
    private(set) var level = 0.0
    private var lastBuffer: Date?
    private var lastSound: Date?

    mutating func update(_ level: Double, at date: Date = Date()) {
        self.level = level
        lastBuffer = date
        if level >= 0.008 { lastSound = date }
    }

    func hasInput(at date: Date) -> Bool {
        lastBuffer.map { date.timeIntervalSince($0) < 2 } ?? false
    }

    func hasSound(at date: Date) -> Bool {
        lastSound.map { date.timeIntervalSince($0) < 0.8 } ?? false
    }
}

enum MeetingSourceMode: String, CaseIterable {
    case application = "App or browser"
    case systemAudio = "System audio"
    case directAudio = "Direct audio"
}

enum TranscriptionLanguage: String, CaseIterable {
    case taglish, en, tl, es, fr, ja, ko, zh, auto

    var label: String {
        switch self {
        case .taglish: return "Taglish"
        case .en: return "English"
        case .tl: return "Tagalog"
        case .es: return "Spanish"
        case .fr: return "French"
        case .ja: return "Japanese"
        case .ko: return "Korean"
        case .zh: return "Chinese"
        case .auto: return "Auto detect"
        }
    }
}

@MainActor
final class MeetingModel: NSObject, ObservableObject, SCContentSharingPickerObserver {
    @Published var status = "Start transcribing and choose your meeting app."
    @Published var transcriptionLanguage = TranscriptionLanguage(
        rawValue: UserDefaults.standard.string(forKey: "transcriptionLanguage") ?? ""
    ) ?? .taglish {
        didSet { UserDefaults.standard.set(transcriptionLanguage.rawValue, forKey: "transcriptionLanguage") }
    }
    @Published var sourceMode: MeetingSourceMode = .application
    @Published private(set) var captureProblem = ""
    @Published private(set) var selectedSource = "None selected"
    @Published fileprivate var meetingSignal = AudioSignal()
    @Published fileprivate var microphoneSignal = AudioSignal()
    @Published var recording = false
    @Published var busy = false
    @Published var folder: URL?
    @Published var helperEnabled = false {
        didSet {
            helperGeneration += 1
            suggestion = ""
            lastAutomaticSuggestion = ""
            unreadAssistantExcerpts = 0
            helperStatus = helperEnabled ? "Waiting for meeting speech…" : "AI Helper is off."
        }
    }
    @Published var suggestion = ""
    @Published private(set) var assistantWorking = false
    private var unreadAssistantExcerpts = 0
    private var lastAutomaticSuggestion = ""
    private var helperGeneration = 0
    @Published var helperStatus = "AI Helper is off."
    @Published var liveStatus = "Waiting for meeting audio…"
    @Published var liveNotes: [String] = []
    private var liveWorking = false
    private var pendingChunk: URL?
    private var liveSession = UUID()
    private var recorder: Recorder?

    private var choosingSource = false

    func chooseSource() {
        guard !busy, !recording else { return }
        busy = true
        if sourceMode == .directAudio {
            status = "Starting direct system audio capture…"
            Task { await start(filter: nil) }
            return
        }
        choosingSource = true
        status = sourceMode == .application
            ? "Select the app or browser playing your meeting audio."
            : "Select a display to capture system audio, including other apps."
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = sourceMode == .application ? [.singleApplication] : [.singleDisplay]
        if let identifier = Bundle.main.bundleIdentifier {
            configuration.excludedBundleIDs = [identifier]
        }
        configuration.allowsChangingSelectedContent = false
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    private func closePicker() {
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor [weak self] in
            guard let self, self.choosingSource else { return }
            self.choosingSource = false
            await self.start(filter: filter)
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor [weak self] in
            self?.endSourceSelection(message: "Selection canceled. Choose a meeting app when you’re ready.")
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.endSourceSelection(message: message)
        }
    }

    private func endSourceSelection(message: String) {
        guard choosingSource else { return }
        choosingSource = false
        closePicker()
        busy = false
        status = message
    }

    private func start(filter: SCContentFilter?) async {
        defer { busy = false }
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            let folder = try createMeetingFolder(under: root, on: Date())
            self.folder = folder
            captureProblem = ""
            selectedSource = filter.map(sourceName(for:)) ?? "Direct system audio"
            meetingSignal = AudioSignal()
            microphoneSignal = AudioSignal()
            let session = UUID()
            liveSession = session
            let recorder = Recorder(folder: folder)
            recorder.onCaptureProblem = { [weak self] message in
                Task { @MainActor in
                    guard let self, self.liveSession == session else { return }
                    if !self.captureProblem.isEmpty { self.captureProblem += "\n" }
                    self.captureProblem += message
                }
            }
            recorder.onAudioLevel = { [weak self] isMicrophone, level in
                Task { @MainActor in
                    guard let self, self.recording, self.liveSession == session else { return }
                    if isMicrophone {
                        self.microphoneSignal.update(level)
                    } else {
                        self.meetingSignal.update(level)
                    }
                }
            }
            recorder.onInterrupt = { [weak self] error in
                Task { @MainActor in await self?.stop(interruption: error) }
            }
            recorder.onQuestionAudio = { [weak self] directory in
                Task { @MainActor in
                    guard let self else {
                        try? FileManager.default.removeItem(at: directory)
                        return
                    }
                    await self.processLiveAudio(directory)
                }
            }
            liveNotes = []
            suggestion = ""
            lastAutomaticSuggestion = ""
            unreadAssistantExcerpts = 0
            helperStatus = helperEnabled ? "Waiting for meeting speech…" : "AI Helper is off."
            liveStatus = "Waiting for meeting audio…"
            try await recorder.start(filter: filter)
            self.recorder = recorder
            recording = true
            status = "Recording \(selectedSource) · \(folder.lastPathComponent)"
        } catch {
            closePicker()
            status = error.localizedDescription
        }
    }

    func stop(interruption: Error? = nil) async {
        guard let recorder else { return }
        self.recorder = nil
        if let pendingChunk { try? FileManager.default.removeItem(at: pendingChunk) }
        pendingChunk = nil
        helperGeneration += 1
        unreadAssistantExcerpts = 0
        busy = true
        recording = false
        defer { busy = false }
        do {
            try await recorder.finish(alreadyStopped: interruption != nil)
            closePicker()
            await makeNotes()
            if let interruption {
                status += " Capture was interrupted: \(interruption.localizedDescription)"
            }
        } catch {
            if SCContentSharingPicker.shared.isActive { closePicker() }
            status = error.localizedDescription
        }
    }

    private func sourceName(for filter: SCContentFilter) -> String {
        if sourceMode == .systemAudio { return "System audio" }
        if #available(macOS 15.2, *) {
            let window = filter.includedWindows.first
            let app = filter.includedApplications.first ?? window?.owningApplication
            if let name = app?.applicationName, !name.isEmpty { return name }
            if let title = window?.title, !title.isEmpty { return title }
        }
        return "App selected in the macOS picker"
    }

    private func createMeetingFolder(under support: URL, on date: Date) throws -> URL {
        let parent = support.appendingPathComponent("Meeting Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let base = "Meeting \(formatter.string(from: date))"
        var name = base
        var number = 2
        while true {
            let directory = parent.appendingPathComponent(name, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                return directory
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                name = "\(base) (\(number))"
                number += 1
            }
        }
    }

    private func processLiveAudio(_ directory: URL) async {
        guard recording else {
            try? FileManager.default.removeItem(at: directory)
            return
        }
        if liveWorking {
            if let pendingChunk { try? FileManager.default.removeItem(at: pendingChunk) }
            pendingChunk = directory
            return
        }
        liveWorking = true
        defer { liveWorking = false }
        var next: URL? = directory
        while let chunk = next {
            await processLiveChunk(chunk, session: liveSession)
            next = pendingChunk
            pendingChunk = nil
        }
    }

    private func processLiveChunk(_ directory: URL, session: UUID) async {
        defer { try? FileManager.default.removeItem(at: directory) }
        guard recording, session == liveSession else { return }
        liveStatus = "Transcribing meeting audio…"
        let transcript = await runHelper(directory: directory, mode: "live-transcript")
        guard recording, session == liveSession else { return }
        guard transcript.success else {
            liveStatus = transcript.output
            if helperEnabled { helperStatus = transcript.output }
            return
        }
        guard !transcript.output.isEmpty else {
            liveStatus = "Listening for speech…"
            return
        }
        if let folder {
            do {
                let preview = folder.appendingPathComponent("live-transcript.txt")
                let data = Data((transcript.output + "\n").utf8)
                if FileManager.default.fileExists(atPath: preview.path) {
                    let file = try FileHandle(forWritingTo: preview)
                    defer { try? file.close() }
                    try file.seekToEnd()
                    try file.write(contentsOf: data)
                } else {
                    try data.write(to: preview, options: .atomic)
                }
            } catch {
                liveStatus = "Live transcript couldn’t be saved: \(error.localizedDescription)"
            }
        }
        liveNotes.append(transcript.output)
        if liveNotes.count > 40 { liveNotes.removeFirst() }
        if !liveStatus.hasPrefix("Live transcript couldn’t") { liveStatus = "Listening for speech…" }
        if helperEnabled {
            unreadAssistantExcerpts += 1
            scheduleAssistantCheck()
        }
    }

    private func scheduleAssistantCheck() {
        guard recording, helperEnabled, !assistantWorking, unreadAssistantExcerpts > 0 else { return }
        Task { await requestSuggestion(question: "", session: liveSession) }
    }

    func askAssistant(_ question: String) async {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        await requestSuggestion(question: question, session: liveSession)
    }

    private func requestSuggestion(question: String, session: UUID) async {
        let automatic = question.isEmpty
        guard helperEnabled, !assistantWorking, session == liveSession,
              !automatic || (recording && unreadAssistantExcerpts > 0) else { return }
        assistantWorking = true
        defer {
            assistantWorking = false
            scheduleAssistantCheck()
        }
        let generation = helperGeneration
        let newCount = automatic ? min(unreadAssistantExcerpts, liveNotes.count) : 0
        if automatic { unreadAssistantExcerpts = 0 }
        let context = liveNotes.dropLast(newCount).suffix(6).joined(separator: "\n")
        let latest = liveNotes.suffix(newCount).joined(separator: "\n")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mocha-assistant-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        helperStatus = automatic ? "Checking recent audio for something you can respond to…" : "Drafting an answer…"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let request = ["context": String(context.suffix(4500)), "question": String(question.prefix(2000)),
                           "latest": String(latest.suffix(4500)), "previous": lastAutomaticSuggestion]
            let data = try JSONEncoder().encode(request)
            try data.write(to: directory.appendingPathComponent("assistant-request.json"), options: .atomic)
        } catch {
            helperStatus = error.localizedDescription
            return
        }
        let result = await runHelper(directory: directory, mode: "live-suggestion")
        guard helperEnabled, generation == helperGeneration, session == liveSession else { return }
        if result.success && !result.output.isEmpty {
            suggestion = result.output
            if automatic { lastAutomaticSuggestion = result.output }
            helperStatus = automatic ? "Suggestion ready" : "Answer ready"
        } else if result.success {
            helperStatus = "Listening for a question or request…"
        } else {
            helperStatus = result.output
        }
    }

    func openRecordingsFolder() {
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let directory = support.appendingPathComponent("Meeting Notes", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(directory)
        } catch {
            status = error.localizedDescription
        }
    }

    var hasRecordedAudio: Bool {
        guard let folder else { return false }
        return ["meeting.caf", "microphone.caf"].contains {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }

    func transcribeRecording() async {
        guard !busy, !recording else { return }
        if !hasRecordedAudio {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.prompt = "Choose recording"
            panel.directoryURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("Meeting Notes", isDirectory: true)
            guard panel.runModal() == .OK, let directory = panel.url else { return }
            folder = directory
        }
        guard let folder, hasRecordedAudio else {
            status = "Choose a meeting folder containing meeting.caf or microphone.caf."
            return
        }
        busy = true
        defer { busy = false }
        status = "Transcribing recording…"
        let result = await runHelper(directory: folder, mode: "retranscribe")
        status = result.success ? "Transcript ready." : result.output
    }

    func retryNotes() async {
        busy = true
        defer { busy = false }
        await makeNotes()
    }

    private func makeNotes() async {
        guard let folder else { return }
        let mode = helperEnabled ? "notes" : "transcript"
        status = helperEnabled ? "Transcribing and writing notes locally…" : "Saving the full transcript…"
        let result = await runHelper(directory: folder, mode: mode)
        status = result.success ? (mode == "notes" ? "Transcript and AI notes ready." : "Transcript ready.") : result.output
    }

    private func runHelper(directory: URL, mode: String) async -> (success: Bool, output: String) {
        guard let helper = Bundle.main.url(forResource: "notes", withExtension: "py") else {
            return (false, "The notes helper is missing. Reinstall Mocha Minutes.")
        }
        let language = transcriptionLanguage.rawValue
        return await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["python3", helper.path, directory.path, mode, language]
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin")
            process.environment = environment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let detail = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let success = process.terminationStatus == 0
                return (success, !success && detail.isEmpty ? "Audio processing failed. Open the meeting folder to check your files." : detail)
            } catch {
                return (false, error.localizedDescription)
            }
        }.value
    }

    var notesURL: URL? {
        guard let url = folder?.appendingPathComponent("notes.md"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }
}

@main
struct MeetingNotesApp: App {
    @StateObject private var model = MeetingModel()

    var body: some Scene {
        MenuBarExtra("Mocha Minutes by The Geekly Gal", systemImage: model.recording ? "record.circle.fill" : "cup.and.saucer") {
            MeetingMenu(model: model)
        }
        Window("Mocha Minutes by The Geekly Gal", id: "meeting") {
            MeetingPanel(model: model)
        }
        .defaultSize(width: 530, height: 660)
        Window("AI Helper", id: "ai-helper") {
            HelperWindow(model: model)
        }
        .defaultSize(width: 420, height: 330)
    }
}

private struct MeetingMenu: View {
    @ObservedObject var model: MeetingModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open Mocha Minutes") {
            openWindow(id: "meeting")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Open AI Helper") {
            openWindow(id: "ai-helper")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Open recordings folder") { model.openRecordingsFolder() }
        Divider()
        Button("Quit") { NSApp.terminate(nil) }
            .disabled(model.busy || model.recording)
    }
}

private struct HelperWindow: View {
    @ObservedObject var model: MeetingModel
    @State private var question = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Enable AI", isOn: $model.helperEnabled)
            Text(model.helperStatus).foregroundStyle(.secondary)
            if model.helperEnabled, let latest = model.liveNotes.last {
                DisclosureGroup("What the helper heard") {
                    Text(latest)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
            }
            HStack {
                TextField("Ask for an answer or next step", text: $question)
                    .onSubmit(ask)
                Button("Ask", action: ask)
                    .disabled(!canAsk)
            }
            .disabled(!model.helperEnabled || model.assistantWorking)
            ScrollView {
                Text(model.suggestion.isEmpty ? "Ask a question here, or turn on AI during a meeting for automatic suggestions." : model.suggestion)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(20)
        .frame(minWidth: 320, minHeight: 200)
    }

    private var canAsk: Bool {
        model.helperEnabled && !model.assistantWorking &&
            !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func ask() {
        guard canAsk else { return }
        let request = question
        Task { await model.askAssistant(request) }
    }
}

private struct MeetingPanel: View {
    @ObservedObject var model: MeetingModel
    @State private var showingHelp = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme

    private var dark: Bool { colorScheme == .dark }
    private var cream: Color {
        dark ? Color(red: 0.15, green: 0.10, blue: 0.09) : Color(red: 0.99, green: 0.96, blue: 0.92)
    }
    private var latte: Color {
        dark ? Color(red: 0.22, green: 0.15, blue: 0.14) : Color(red: 0.96, green: 0.90, blue: 0.84)
    }
    private var rose: Color {
        dark ? Color(red: 0.95, green: 0.71, blue: 0.70) : Color(red: 0.50, green: 0.22, blue: 0.25)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            sourceCard
            statusRow
            captureButton
            HStack {
                Toggle("Enable AI", isOn: $model.helperEnabled)
                Spacer()
                Button("Open AI Helper") { openWindow(id: "ai-helper") }
            }
            .onChange(of: model.helperEnabled) { _, enabled in
                if enabled { openWindow(id: "ai-helper") }
            }

            if model.recording {
                Text("Live notes").font(.headline)
                Text(model.liveStatus).font(.caption).foregroundStyle(.secondary)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(model.liveNotes.enumerated()), id: \.offset) { entry in
                                Text(entry.element).textSelection(.enabled)
                            }
                            Color.clear.frame(height: 1).id("latest")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: model.liveNotes) { _, _ in proxy.scrollTo("latest", anchor: .bottom) }
                }
                .frame(minHeight: 85)
            }

            HStack {
                Button("Open recordings folder") { model.openRecordingsFolder() }
                Button("Re-transcribe recording") { Task { await model.transcribeRecording() } }
                    .disabled(model.busy || model.recording)
            }

            if let folder = model.folder, !model.recording, !model.busy {
                Divider()
                results(in: folder)
            }

            Divider()
            HStack {
                Label("Processed on this Mac", systemImage: "lock")
                    .foregroundStyle(.secondary)
                Spacer()
                Link("Report an issue", destination: URL(string: "https://github.com/allanajyan/recappuccino/issues")!)
                Button("How to use") { showingHelp.toggle() }
                    .buttonStyle(.borderless)
                    .popover(isPresented: $showingHelp) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("How to use").font(.headline)
                            Text("1. Open Zoom, Teams, or your meeting browser.")
                            Text("2. Tell participants before recording. Click Start Transcribing, select the meeting app in the macOS picker, and allow microphone access if asked.")
                            Text("3. Read Live notes during the call. Click Stop Transcribing to save the full transcript.")
                            Text("Enable AI for private suggestions and a summary after recording.")
                        }
                        .padding(16)
                        .frame(width: 330)
                    }
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.borderless)
                    .disabled(model.busy || model.recording)
            }
            .font(.caption)
        }
        .padding(20)
        .frame(minWidth: 420, minHeight: 300, alignment: .topLeading)
        .background(cream)
        .tint(rose)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "cup.and.saucer.fill")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(rose)
                .frame(width: 46, height: 46)
                .background(latte, in: RoundedRectangle(cornerRadius: 14))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Mocha Minutes")
                    .font(.system(size: 25, weight: .semibold, design: .serif))
                Link("by The Geekly Gal", destination: URL(string: "https://projects.thegeeklygal.com/")!)
                    .font(.subheadline)
                    .foregroundStyle(rose)
                    .accessibilityHint("Opens the creator’s portfolio in your browser")
            }
        }
    }

    private var sourceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Audio source", selection: $model.sourceMode) {
                ForEach(MeetingSourceMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .disabled(model.busy || model.recording)
            Picker("Transcription language", selection: $model.transcriptionLanguage) {
                ForEach(TranscriptionLanguage.allCases, id: \.self) { language in
                    Text(language.label).tag(language)
                }
            }
            .pickerStyle(.menu)
            .disabled(model.busy || model.recording)
            if model.recording {
                Label("Recording: \(model.selectedSource)", systemImage: "app.badge")
                    .font(.subheadline.weight(.semibold))
            } else if model.sourceMode != .application {
                Text("Includes audio from other apps and notifications.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            TimelineView(.periodic(from: .now, by: 0.25)) { timeline in
                meter("Meeting audio", signal: model.meetingSignal, now: timeline.date,
                      active: "Sound detected from meeting app")
                meter("Microphone", signal: model.microphoneSignal, now: timeline.date,
                      active: "Mic sound detected")
            }
            if !model.captureProblem.isEmpty {
                Text(model.captureProblem)
                    .font(.caption)
                    .foregroundStyle(rose)
                    .textSelection(.enabled)
            }
            if model.recording, let folder = model.folder {
                Button("Open \(folder.lastPathComponent)") { NSWorkspace.shared.open(folder) }
                    .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(latte, in: RoundedRectangle(cornerRadius: 14))
    }

    private func meter(_ name: String, signal: AudioSignal, now: Date, active: String) -> some View {
        let receiving = model.recording && signal.hasInput(at: now)
        let sounding = receiving && signal.hasSound(at: now)
        let message = sounding ? active : receiving ? "Connected · Quiet" : model.recording ? "Waiting for audio" : "Idle"
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(name)
                Spacer()
                Text(message).foregroundStyle(.secondary)
            }
            .font(.caption)
            ProgressView(value: receiving ? sqrt(signal.level) : 0)
                .accessibilityLabel(name)
                .accessibilityValue(message)
        }
    }

    private var statusRow: some View {
        HStack(alignment: .top, spacing: 9) {
            if model.busy {
                ProgressView().controlSize(.small).accessibilityLabel("Working")
            } else {
                Image(systemName: model.recording ? "record.circle.fill" : "info.circle")
                    .foregroundStyle(rose)
                    .accessibilityHidden(true)
            }
            Text(model.status)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private var captureButton: some View {
        Button {
            if model.recording { Task { await model.stop() } }
            else { model.chooseSource() }
        } label: {
            Label(model.recording ? "Stop Transcribing" : "Start Transcribing",
                  systemImage: model.recording ? "stop.fill" : "record.circle")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(model.busy)
    }

    private func results(in folder: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let transcript = folder.appendingPathComponent("transcript.txt")
            if FileManager.default.fileExists(atPath: transcript.path) {
                Button("Open transcript") { NSWorkspace.shared.open(transcript) }
                    .buttonStyle(.bordered)
            }
            if let notes = model.notesURL {
                HStack {
                    Button {
                        NSWorkspace.shared.open(notes)
                    } label: {
                        Label("Open notes", systemImage: "doc.text")
                    }
                    Button {
                        guard let text = try? String(contentsOf: notes, encoding: .utf8) else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        model.status = "Notes copied."
                    } label: {
                        Label("Copy notes", systemImage: "doc.on.doc")
                    }
                }
                .buttonStyle(.bordered)
            } else if model.hasRecordedAudio {
                Button(model.helperEnabled ? "Retry notes" : "Retry transcript") { Task { await model.retryNotes() } }
            }
            Button {
                NSWorkspace.shared.open(folder)
            } label: {
                Label("Open meeting folder", systemImage: "folder")
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
    }
}
