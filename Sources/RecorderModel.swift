import AppKit
import CoreAudio
import SwiftUI

@MainActor
final class RecorderModel: ObservableObject {
    static let shared = RecorderModel()

    enum Source: String, CaseIterable, Identifiable {
        case rekordbox, wholeMac
        var id: String { rawValue }
        var title: String { self == .rekordbox ? "Rekordbox only" : "All Mac audio" }
    }

    struct ChannelOption: Identifiable, Hashable {
        let id: String
        let title: String
        let stream: Int?   // nil = stereo mixdown
        let offset: Int
    }

    // Settings
    @Published var source: Source
    @Published var devices: [OutputDevice] = []
    @Published var selectedDeviceUID: String
    @Published var channelOptions: [ChannelOption] = []
    @Published var selectedChannelID: String
    @Published var gainDB: Double {
        didSet { applyGain(); UserDefaults.standard.set(gainDB, forKey: "gainDB") }
    }
    @Published var folder: URL

    // State
    @Published private(set) var isCapturing = false
    @Published private(set) var isRecording = false
    @Published private(set) var statusText = "booting…"
    @Published var errorText: String?
    @Published var hintText: String?
    @Published private(set) var levelL: Float = -120
    @Published private(set) var levelR: Float = -120
    @Published private(set) var holdL: Float = -120
    @Published private(set) var holdR: Float = -120
    @Published private(set) var recentPeakDB: Float = -120
    @Published private(set) var clipped = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var bytesWritten: Int64 = 0
    @Published private(set) var currentFile: URL?
    @Published private(set) var lastFile: URL?
    @Published private(set) var spectrum: [Float]
    @Published private(set) var spectrumPeaks: [Float]

    static let bandCount = 72
    private let analyzer = SpectrumAnalyzer(bandCount: RecorderModel.bandCount)
    private let sampleScratch: UnsafeMutablePointer<Float> = {
        let p = UnsafeMutablePointer<Float>.allocate(capacity: SpectrumAnalyzer.fftSize)
        p.initialize(repeating: 0, count: SpectrumAnalyzer.fftSize)
        return p
    }()

    private let engine = CaptureEngine()
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var waitingForRekordbox = false
    private var tickCount = 0
    private var holdUntilL = Date.distantPast
    private var holdUntilR = Date.distantPast
    private var recentPeaks: [Float] = []
    private var statusPrefix = ""
    private var shownRate: Double = 0

    private init() {
        let d = UserDefaults.standard
        spectrum = Array(repeating: SpectrumAnalyzer.floorDB, count: RecorderModel.bandCount)
        spectrumPeaks = Array(repeating: SpectrumAnalyzer.floorDB, count: RecorderModel.bandCount)
        source = Source(rawValue: d.string(forKey: "source") ?? "") ?? .rekordbox
        selectedDeviceUID = d.string(forKey: "deviceUID") ?? ""
        selectedChannelID = d.string(forKey: "channelID") ?? ""
        gainDB = d.object(forKey: "gainDB") as? Double ?? 0
        if let path = d.string(forKey: "folder") {
            folder = URL(fileURLWithPath: path)
        } else {
            let music = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory())
            folder = music.appendingPathComponent("DJ Sets")
        }
    }

    // MARK: Lifecycle

    func launch() {
        applyGain()
        refreshDevices(preferRekordbox: true, resetChannels: false)
        restartCapture()
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func shutdown() {
        stopRecording()
        engine.stop()
    }

    // MARK: Devices & settings

    var selectedDevice: OutputDevice? { devices.first { $0.uid == selectedDeviceUID } }
    var selectedChannel: ChannelOption? { channelOptions.first { $0.id == selectedChannelID } }

    func refreshDevices(preferRekordbox: Bool, resetChannels: Bool) {
        devices = OutputDevice.all()
        var pick: String?
        if preferRekordbox {
            let ids = AudioSystem.outputDevices(of: AudioSystem.rekordboxProcesses())
            pick = devices.first { ids.contains($0.id) }?.uid
        }
        if pick == nil, devices.contains(where: { $0.uid == selectedDeviceUID }) {
            pick = selectedDeviceUID
        }
        if pick == nil, let def = AudioSystem.defaultOutputID() {
            pick = devices.first { $0.id == def }?.uid
        }
        let changed = (pick ?? "") != selectedDeviceUID
        selectedDeviceUID = pick ?? devices.first?.uid ?? ""
        rebuildChannelOptions(resetSelection: resetChannels || changed)
    }

    func rebuildChannelOptions(resetSelection: Bool) {
        var options = [ChannelOption(id: "mix", title: "Everything (stereo mixdown)", stream: nil, offset: 0)]
        if let device = selectedDevice, device.totalChannels > 2 {
            var global = 0
            for (stream, count) in device.streamChannels.enumerated() {
                var offset = 0
                while offset < count {
                    let n = global + offset + 1
                    var title = count - offset >= 2 ? "Ch \(n)–\(n + 1)" : "Ch \(n)"
                    if global + offset == 0 { title += " (usually Master)" }
                    options.append(ChannelOption(id: "s\(stream)o\(offset)", title: title, stream: stream, offset: offset))
                    offset += 2
                }
                global += count
            }
        }
        channelOptions = options
        if resetSelection || !options.contains(where: { $0.id == selectedChannelID }) {
            selectedChannelID = options.count > 1 ? options[1].id : "mix"
        }
    }

    func deviceChanged() {
        rebuildChannelOptions(resetSelection: true)
        settingsChanged()
    }

    func settingsChanged() {
        let d = UserDefaults.standard
        spectrum = Array(repeating: SpectrumAnalyzer.floorDB, count: RecorderModel.bandCount)
        spectrumPeaks = Array(repeating: SpectrumAnalyzer.floorDB, count: RecorderModel.bandCount)
        d.set(source.rawValue, forKey: "source")
        d.set(selectedDeviceUID, forKey: "deviceUID")
        d.set(selectedChannelID, forKey: "channelID")
        restartCapture()
    }

    func reconnect() {
        refreshDevices(preferRekordbox: true, resetChannels: false)
        restartCapture()
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            folder = url
            UserDefaults.standard.set(url.path, forKey: "folder")
        }
    }

    private func applyGain() {
        engine.setGain(Float(pow(10, gainDB / 20)))
    }

    // MARK: Capture

    func restartCapture() {
        guard !isRecording else { return }
        errorText = nil
        hintText = nil
        waitingForRekordbox = false

        var processes: [AudioObjectID]?
        if source == .rekordbox {
            let found = AudioSystem.rekordboxProcesses()
            if found.isEmpty {
                engine.stop()
                engine.clearSamples()
                isCapturing = false
                waitingForRekordbox = true
                statusText = "waiting for rekordbox… open it and I will connect"
                return
            }
            processes = found
            let rbDevices = AudioSystem.outputDevices(of: found)
            if selectedChannel?.stream != nil, let device = selectedDevice,
               !rbDevices.isEmpty, !rbDevices.contains(device.id) {
                let name = devices.first { rbDevices.contains($0.id) }?.name ?? "another output"
                hintText = "Rekordbox seems to be playing to \"\(name)\". Pick it in settings or press reconnect."
            }
        }

        let option = selectedChannel
        let config = CaptureEngine.Config(
            includeOnly: processes,
            tapDeviceUID: option?.stream == nil ? nil : selectedDeviceUID,
            stream: option?.stream ?? 0,
            channelOffset: option?.offset ?? 0,
            clockDeviceUID: selectedDeviceUID.isEmpty ? nil : selectedDeviceUID
        )
        do {
            try engine.start(config)
            isCapturing = true
            let what = source == .rekordbox ? "rekordbox" : "all audio"
            let device = selectedDevice?.name ?? "output"
            let channels = option?.stream == nil ? "stereo" : (option?.title.components(separatedBy: " (").first ?? "")
            statusPrefix = "\(what) → \(device) · \(channels)"
            shownRate = 0
        } catch {
            isCapturing = false
            statusText = "no audio connection"
            errorText = error.localizedDescription
        }
    }

    // MARK: Recording

    func toggleRecording() {
        isRecording ? stopRecording() : startRecording()
    }

    func startRecording() {
        guard !isRecording else { return }
        if !isCapturing { restartCapture() }
        guard isCapturing else {
            if errorText == nil { errorText = "Open Rekordbox first." }
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = newFileURL()
            try engine.startRecording(to: url)
            currentFile = url
            isRecording = true
            clipped = false
            elapsed = 0
            bytesWritten = 0
            errorText = nil
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Recording a DJ set")
        } catch {
            errorText = "Could not start recording: \(error.localizedDescription)"
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        engine.stopRecording()
        isRecording = false
        lastFile = currentFile
        currentFile = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    func resetClip() {
        engine.resetClip()
        clipped = false
    }

    private func newFileURL() -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH-mm"
        let base = "DJ Set \(formatter.string(from: Date()))"
        var url = folder.appendingPathComponent("\(base).wav")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) \(n).wav")
            n += 1
        }
        return url
    }

    // MARK: Meters

    private func toDB(_ peak: Float) -> Float {
        peak > 0.000_001 ? 20 * log10(peak) : -120
    }

    private func tick() {
        tickCount += 1
        if waitingForRekordbox, !isRecording, tickCount % 60 == 0,
           !AudioSystem.rekordboxProcesses().isEmpty {
            refreshDevices(preferRekordbox: true, resetChannels: false)
            restartCapture()
        }

        let snap = engine.takeSnapshot()
        let now = Date()
        let dbL = toDB(snap.peakL)
        let dbR = toDB(snap.peakR)

        levelL = max(dbL, levelL - 1.0)
        levelR = max(dbR, levelR - 1.0)
        if dbL >= holdL { holdL = dbL; holdUntilL = now.addingTimeInterval(1.5) }
        else if now > holdUntilL { holdL = max(dbL, holdL - 0.7) }
        if dbR >= holdR { holdR = dbR; holdUntilR = now.addingTimeInterval(1.5) }
        else if now > holdUntilR { holdR = max(dbR, holdR - 0.7) }

        recentPeaks.append(max(dbL, dbR))
        if recentPeaks.count > 90 { recentPeaks.removeFirst(recentPeaks.count - 90) }
        recentPeakDB = recentPeaks.max() ?? -120

        if snap.clipped && !clipped { clipped = true }

        updateSpectrum()

        if isCapturing {
            let rate = engine.effectiveSampleRate
            if rate != shownRate {
                shownRate = rate
                statusText = "\(statusPrefix) · \(String(format: "%g", rate / 1000)) kHz"
            }
        }

        if isRecording {
            elapsed = Double(snap.framesWritten) / engine.effectiveSampleRate
            bytesWritten = snap.framesWritten * 6
            if let error = snap.writeError {
                stopRecording()
                errorText = "Recording stopped: \(error)"
            }
        }
    }

    private func updateSpectrum() {
        let fresh: [Float]
        if isCapturing {
            engine.copyLatestSamples(into: sampleScratch, count: SpectrumAnalyzer.fftSize)
            fresh = analyzer.analyze(sampleScratch, sampleRate: engine.effectiveSampleRate)
        } else {
            fresh = Array(repeating: SpectrumAnalyzer.floorDB, count: RecorderModel.bandCount)
        }
        var bars = spectrum
        var peaks = spectrumPeaks
        for i in 0..<RecorderModel.bandCount {
            bars[i] = max(fresh[i], bars[i] - 1.5)
            peaks[i] = max(fresh[i], peaks[i] - 0.35)
        }
        spectrum = bars
        spectrumPeaks = peaks
    }

    var advice: (text: String, color: Color) {
        guard isCapturing else { return ("", Theme.dim) }
        if clipped {
            return ("> CLIPPING. Lower Master in Rekordbox or gain in settings", Theme.alert)
        }
        switch recentPeakDB {
        case ..<(-60): return ("> silence. play a track", Theme.dim)
        case ..<(-18): return ("> too quiet. raise Master or gain", Theme.text)
        case ..<(-1): return ("> level ok", Theme.text)
        default: return ("> on the edge. turn it down a bit", Theme.bright)
        }
    }
}
