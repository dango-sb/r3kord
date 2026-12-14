import AppKit
import Combine
import SwiftUI

@main
struct DJSetRecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var model = RecorderModel.shared

    var body: some Scene {
        Window("DJ Set Recorder", id: "main") {
            ContentView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(Theme.green)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        RecorderModel.shared.launch()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        RecorderModel.shared.shutdown()
    }
}

// MARK: - Theme

enum Theme {
    static let green = Color(red: 0, green: 1, blue: 0.255)          // #00FF41 accent
    static let text = Color(red: 0.42, green: 0.96, blue: 0.55)      // soft phosphor green for reading
    static let bright = Color(red: 0.78, green: 1, blue: 0.82)       // near-white green
    static let dim = Color(red: 0.42, green: 0.96, blue: 0.55).opacity(0.78)
    static let faint = Color(red: 0, green: 1, blue: 0.255).opacity(0.2)
    static let deep = Color(red: 0, green: 0.28, blue: 0.08)
    static let alert = Color(red: 1, green: 0.2, blue: 0.2)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

// MARK: - Main window

struct ContentView: View {
    @EnvironmentObject var model: RecorderModel
    @State private var showSettings = false
    @AppStorage("analyzerMode") private var mode = "spectrum"
    @State private var blink = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Status line
            HStack(spacing: 8) {
                Text(model.isRecording ? "● REC" : (model.isCapturing ? "● LIVE" : "○ IDLE"))
                    .foregroundStyle(model.isRecording ? (blink ? Theme.green : Theme.dim) : (model.isCapturing ? Theme.green : Theme.dim))
                Text(model.statusText)
                    .foregroundStyle(Theme.dim)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(Theme.mono(12))

            // Record + timer
            HStack(spacing: 22) {
                RecordButton(isRecording: model.isRecording) { model.toggleRecording() }
                VStack(alignment: .leading, spacing: 4) {
                    Text(formatTime(model.elapsed))
                        .font(Theme.mono(40, .light))
                        .foregroundStyle(model.isRecording ? Theme.green : Theme.dim)
                        .shadow(color: Theme.green.opacity(model.isRecording ? 0.6 : 0), radius: 8)
                    Text(subline)
                        .font(Theme.mono(12))
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            // Level meters
            VStack(spacing: 6) {
                MeterBar(label: "L", level: model.levelL, hold: model.holdL)
                MeterBar(label: "R", level: model.levelR, hold: model.holdR)
                MeterScale().padding(.leading, 20)
            }

            HStack {
                Text(model.advice.text)
                    .font(Theme.mono(13, .medium))
                    .foregroundStyle(model.advice.color)
                Spacer()
                ClipLight(on: model.clipped) { model.resetClip() }
            }

            // Frequency analyzer
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    ModeTab(title: "SPECTRUM", selected: mode == "spectrum") { mode = "spectrum" }
                    ModeTab(title: "SPECTROGRAM", selected: mode == "spectrogram") { mode = "spectrogram" }
                    Spacer()
                }
                if mode == "spectrogram" {
                    SpectrogramView(image: model.spectrogram)
                } else {
                    SpectrumView(bands: model.spectrum, peaks: model.spectrumPeaks)
                }
            }

            if let last = model.lastFile, !model.isRecording {
                TextButton(title: "[ show last recording in finder ]") {
                    NSWorkspace.shared.activateFileViewerSelecting([last])
                }
            }

            if let hint = model.hintText {
                Text("> " + hint)
                    .font(Theme.mono(12))
                    .foregroundStyle(Theme.bright)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.errorText {
                Text("> ERROR: " + error)
                    .font(Theme.mono(12))
                    .foregroundStyle(Theme.alert)
                    .fixedSize(horizontal: false, vertical: true)
            }

            TextButton(title: showSettings ? "[ − settings ]" : "[ + settings ]") {
                showSettings.toggle()
            }
            if showSettings {
                SettingsView()
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 30)
        .padding(.bottom, 22)
        .frame(width: 580)
        .background(Color.black)
        .onReceive(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()) { _ in
            blink.toggle()
        }
    }

    private var subline: String {
        if model.isRecording {
            let name = model.currentFile?.lastPathComponent ?? ""
            return "\(formatBytes(model.bytesWritten)) · \(name)"
        }
        return model.isCapturing ? "ready · wav 24-bit · ⌘R" : "no signal source"
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: RecorderModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingRow(label: "source") {
                Picker("", selection: $model.source) {
                    ForEach(RecorderModel.Source.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
            }
            SettingRow(label: "output") {
                Picker("", selection: $model.selectedDeviceUID) {
                    ForEach(model.devices) { Text($0.name).tag($0.uid) }
                }
                .labelsHidden()
            }
            SettingRow(label: "channels") {
                Picker("", selection: $model.selectedChannelID) {
                    ForEach(model.channelOptions) { Text($0.title).tag($0.id) }
                }
                .labelsHidden()
            }
            SettingRow(label: "gain") {
                HStack {
                    Slider(value: $model.gainDB, in: -12...12, step: 0.5)
                    Text(String(format: "%+.1f dB", model.gainDB))
                        .foregroundStyle(Theme.text)
                        .frame(width: 76, alignment: .trailing)
                    TextButton(title: "[0]") { model.gainDB = 0 }
                }
            }
            SettingRow(label: "folder") {
                HStack {
                    Text(model.folder.path)
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer()
                    TextButton(title: "[choose]") { model.chooseFolder() }
                    TextButton(title: "[open]") {
                        try? FileManager.default.createDirectory(at: model.folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(model.folder)
                    }
                }
            }
            TextButton(title: "[ reconnect ]") { model.reconnect() }
                .padding(.top, 2)
        }
        .font(Theme.mono(12))
        .padding(12)
        .overlay(Rectangle().strokeBorder(Theme.faint, lineWidth: 1))
        .disabled(model.isRecording)
        .opacity(model.isRecording ? 0.5 : 1)
        .onChange(of: model.source) { model.settingsChanged() }
        .onChange(of: model.selectedDeviceUID) { model.deviceChanged() }
        .onChange(of: model.selectedChannelID) { model.settingsChanged() }
    }
}

struct SettingRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
                .foregroundStyle(Theme.dim)
                .frame(width: 76, alignment: .leading)
            content()
        }
    }
}

// MARK: - Controls

struct TextButton: View {
    let title: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Theme.mono(12))
                .foregroundStyle(hover ? Theme.bright : Theme.text)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct ModeTab: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Theme.mono(11, selected ? .bold : .regular))
                .foregroundStyle(selected ? Theme.green : Theme.dim)
                .padding(.bottom, 3)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(selected ? Theme.green : Color.clear).frame(height: 1)
                }
        }
        .buttonStyle(.plain)
    }
}

struct RecordButton: View {
    let isRecording: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .strokeBorder(Theme.green.opacity(isRecording ? 1 : 0.6), lineWidth: 1.5)
                    .frame(width: 74, height: 74)
                    .shadow(color: Theme.green.opacity(isRecording ? 0.8 : 0), radius: 10)
                if isRecording {
                    Rectangle()
                        .fill(Theme.green)
                        .frame(width: 22, height: 22)
                } else {
                    Circle()
                        .fill(Theme.green)
                        .frame(width: 26, height: 26)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("r", modifiers: .command)
        .help(isRecording ? "Stop recording (⌘R)" : "Start recording (⌘R)")
    }
}

struct ClipLight: View {
    let on: Bool
    let reset: () -> Void

    var body: some View {
        Button(action: reset) {
            Text("CLIP")
                .font(Theme.mono(11, .bold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .foregroundStyle(on ? Color.black : Theme.dim)
                .background(on ? Theme.alert : Color.clear)
                .overlay(Rectangle().strokeBorder(on ? Theme.alert : Theme.faint, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("Lights up on clipping. Click to reset")
    }
}

// MARK: - Level meter

struct MeterBar: View {
    let label: String
    let level: Float
    let hold: Float

    static let minDB: Float = -48

    static func fraction(_ db: Float) -> CGFloat {
        CGFloat(min(1, max(0, (db - minDB) / -minDB)))
    }

    static let stops: [Gradient.Stop] = {
        let mid = fraction(-12)
        let hot = fraction(-3)
        return [
            .init(color: Theme.deep, location: 0),
            .init(color: Theme.green.opacity(0.7), location: mid),
            .init(color: Theme.green, location: hot),
            .init(color: Theme.bright, location: hot),
            .init(color: Theme.bright, location: 1),
        ]
    }()

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(Theme.mono(11))
                .foregroundStyle(Theme.dim)
                .frame(width: 12)
            GeometryReader { geo in
                let width = geo.size.width
                ZStack(alignment: .leading) {
                    Rectangle().fill(Theme.faint.opacity(0.5))
                    LinearGradient(stops: Self.stops, startPoint: .leading, endPoint: .trailing)
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: width * Self.fraction(level))
                        }
                    if hold > Self.minDB {
                        Rectangle()
                            .fill(hold > -0.5 ? Theme.alert : Theme.bright)
                            .frame(width: 2)
                            .offset(x: max(0, width * Self.fraction(hold) - 2))
                    }
                }
            }
            .frame(height: 8)
        }
    }
}

struct MeterScale: View {
    private let marks: [Float] = [-48, -36, -24, -18, -12, -6, -3, 0]

    var body: some View {
        GeometryReader { geo in
            ForEach(marks, id: \.self) { mark in
                Text("\(Int(mark))")
                    .font(Theme.mono(10))
                    .foregroundStyle(Theme.dim)
                    .fixedSize()
                    .position(x: geo.size.width * MeterBar.fraction(mark), y: 6)
            }
        }
        .frame(height: 12)
    }
}

// MARK: - Spectrum

struct FrequencyMark: Hashable {
    let hz: Float
    let label: String
}

private let frequencyMarks: [FrequencyMark] = [
    .init(hz: 30, label: "30"), .init(hz: 60, label: "60"), .init(hz: 100, label: "100"),
    .init(hz: 250, label: "250"), .init(hz: 500, label: "500"), .init(hz: 1000, label: "1k"),
    .init(hz: 2000, label: "2k"), .init(hz: 4000, label: "4k"), .init(hz: 8000, label: "8k"),
    .init(hz: 16000, label: "16k"),
]

private let zones: [(Float, Float, String)] = [
    (20, 60, "SUB"), (60, 250, "BASS"), (250, 4000, "MIDS"), (4000, 20000, "HIGHS"),
]

struct SpectrumView: View {
    let bands: [Float]
    let peaks: [Float]

    static let minDB: Float = -84
    static func fraction(_ db: Float) -> CGFloat {
        CGFloat(min(1, max(0, (db - minDB) / -minDB)))
    }

    var body: some View {
        VStack(spacing: 4) {
            Canvas { context, size in
                // Zone separators and names
                for zone in zones {
                    let x = size.width * SpectrumAnalyzer.position(of: zone.0)
                    if zone.0 > 20 {
                        var line = Path()
                        line.move(to: CGPoint(x: x, y: 0))
                        line.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(line, with: .color(Theme.faint), lineWidth: 1)
                    }
                    context.draw(
                        Text(zone.2).font(Theme.mono(10)).foregroundColor(Theme.dim),
                        at: CGPoint(x: x + 4, y: 3), anchor: .topLeading)
                }
                // Horizontal dB grid
                for db in stride(from: -72, through: -12, by: 12) {
                    let y = size.height * (1 - Self.fraction(Float(db)))
                    var line = Path()
                    line.move(to: CGPoint(x: 0, y: y))
                    line.addLine(to: CGPoint(x: size.width, y: y))
                    context.stroke(line, with: .color(Theme.faint.opacity(0.6)), lineWidth: 0.5)
                }

                let count = bands.count
                guard count > 0 else { return }
                let barWidth = size.width / CGFloat(count)
                var bars = Path()
                var caps = Path()
                for i in 0..<count {
                    let x = CGFloat(i) * barWidth
                    let h = size.height * Self.fraction(bands[i])
                    bars.addRect(CGRect(x: x + 0.5, y: size.height - h, width: max(1, barWidth - 1.5), height: h))
                    let py = size.height * (1 - Self.fraction(peaks[i]))
                    if peaks[i] > Self.minDB {
                        caps.addRect(CGRect(x: x + 0.5, y: py, width: max(1, barWidth - 1.5), height: 1.5))
                    }
                }
                context.fill(bars, with: .linearGradient(
                    Gradient(colors: [Theme.deep, Theme.green, Theme.bright]),
                    startPoint: CGPoint(x: 0, y: size.height),
                    endPoint: CGPoint(x: 0, y: 0)))
                context.fill(caps, with: .color(Theme.bright))
            }
            .frame(height: 130)
            .overlay(Rectangle().strokeBorder(Theme.faint, lineWidth: 1))

            FrequencyAxis()
        }
    }
}

struct FrequencyAxis: View {
    var body: some View {
        GeometryReader { geo in
            ForEach(frequencyMarks, id: \.hz) { mark in
                Text(mark.label)
                    .font(Theme.mono(10))
                    .foregroundStyle(Theme.dim)
                    .fixedSize()
                    .position(x: geo.size.width * SpectrumAnalyzer.position(of: mark.hz), y: 6)
            }
        }
        .frame(height: 12)
    }
}

struct SpectrogramView: View {
    let image: CGImage?

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Color.black
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.medium)
                }
                GeometryReader { geo in
                    ForEach(frequencyMarks.filter { [60, 250, 1000, 4000, 16000].contains($0.hz) }, id: \.hz) { mark in
                        Text(mark.label)
                            .font(Theme.mono(10))
                            .foregroundStyle(Theme.bright)
                            .shadow(color: .black, radius: 2)
                            .fixedSize()
                            .position(x: geo.size.width - 16,
                                      y: geo.size.height * (1 - SpectrumAnalyzer.position(of: mark.hz)))
                    }
                }
            }
            .frame(height: 130)
            .clipped()
            .overlay(Rectangle().strokeBorder(Theme.faint, lineWidth: 1))

            HStack {
                Text("−10 s")
                Spacer()
                Text("now")
            }
            .font(Theme.mono(10))
            .foregroundStyle(Theme.dim)
        }
    }
}

// MARK: - Formatting

func formatTime(_ t: TimeInterval) -> String {
    let s = Int(t)
    return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
}

func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}
