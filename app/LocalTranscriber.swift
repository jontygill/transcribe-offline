// Local Transcriber: drag a video in, transcribe locally, export a timestamped transcript.
// This app contains no networking code. Transcription runs in a child process that macOS
// sandboxes with all network access denied.
import SwiftUI
import AppKit
import UniformTypeIdentifiers

let supportedExtensions: Set<String> = ["mp4", "mov", "mkv", "avi", "mp3", "wav", "m4a"]

struct Quality: Identifiable, Hashable {
    let id: String      // model folder name
    let label: String
    let beam: Int
    let note: String
}

let qualities = [
    Quality(id: "base", label: "Fast", beam: 1, note: "Quickest: about 0.6× the recording length. Good for clear speech."),
    Quality(id: "small", label: "Balanced", beam: 5, note: "Recommended: about 1.7× the recording length on non-stop speech."),
    Quality(id: "large-v3-turbo", label: "Accurate", beam: 5, note: "Best accuracy: about 2.3× the recording length on non-stop speech."),
]

enum Phase: Equatable { case idle, working, done, failed }

final class Transcriber: ObservableObject {
    static let shared = Transcriber()
    @Published var qualityID = "small"
    var quality: Quality { qualities.first { $0.id == qualityID } ?? qualities[1] }
    @Published var phase: Phase = .idle
    @Published var fileName = ""
    @Published var status = ""
    @Published var fraction: Double = 0
    @Published var transcript = ""
    @Published var summary = ""
    @Published var warnings: [String] = []
    @Published var errorText = ""
    @Published var lastLine = ""
    @Published var exportMessage = ""

    private var process: Process?
    private var buffer = Data()
    private var stderrData = Data()
    private var gotTerminalEvent = false
    private var startedAt = Date()
    private var transcribeStartedAt: Date?
    private(set) var txtURL: URL?
    private(set) var srtURL: URL?
    private var sourceURL: URL?
    private var workDir: URL?

    let projectDir: URL = {
        let p = Bundle.main.object(forInfoDictionaryKey: "LTProjectDir") as? String
            ?? (NSHomeDirectory() + "/Documents/local-transcriber")
        return URL(fileURLWithPath: p)
    }()

    init() {
        // Remove leftovers from earlier sessions; stop the worker if the app quits mid-job.
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("LocalTranscriber"))
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.process?.terminate()
            self?.cleanupWorkDir()
        }
    }

    func modelInstalled(_ q: Quality) -> Bool {
        FileManager.default.fileExists(atPath: projectDir.appendingPathComponent("models/\(q.id)/model.bin").path)
    }

    var eta: String {
        guard phase == .working, let t = transcribeStartedAt, fraction > 0.03 else { return "" }
        let spent = Date().timeIntervalSince(t)
        let left = spent / fraction * (1 - fraction)
        return "about \(Self.clock(left)) left"
    }

    static func clock(_ t: Double) -> String {
        let s = max(0, Int(t))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    func start(_ url: URL, quality: Quality) {
        guard phase != .working else { return }
        guard supportedExtensions.contains(url.pathExtension.lowercased()) else {
            fail("Unsupported file type “.\(url.pathExtension)”. Use MP4, MOV, MKV, AVI, MP3, WAV or M4A.")
            return
        }
        guard modelInstalled(quality) else {
            fail("The \(quality.label) model isn’t installed. In Terminal run:\ncd \(projectDir.path) && .venv/bin/python download_models.py \(quality.id)")
            return
        }
        cleanupWorkDir()
        sourceURL = url
        fileName = url.lastPathComponent
        transcript = ""; summary = ""; warnings = []; errorText = ""; lastLine = ""; exportMessage = ""
        fraction = 0; status = "Starting…"; phase = .working
        buffer = Data(); stderrData = Data(); gotTerminalEvent = false
        startedAt = Date(); transcribeStartedAt = nil

        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalTranscriber/\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        workDir = work

        let python = projectDir.appendingPathComponent(".venv/bin/python").path
        let worker = projectDir.appendingPathComponent("worker.py").path
        let p = Process()
        // OS-level privacy: deny every kind of network access to the worker and its children (FFmpeg).
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        p.arguments = ["-p", "(version 1)(allow default)(deny network*)",
                       python, "-I", worker,
                       "--input", url.path,
                       "--model-dir", projectDir.appendingPathComponent("models/\(quality.id)").path,
                       "--outdir", work.path,
                       "--label", quality.label,
                       "--beam", String(quality.beam)]
        p.currentDirectoryURL = work
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_OFFLINE"] = "1"; env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        env["PYTHONUNBUFFERED"] = "1"; env["OMP_NUM_THREADS"] = "4"
        p.environment = env

        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            DispatchQueue.main.async { self?.consume(d) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            DispatchQueue.main.async { self?.stderrData.append(d) }
        }
        p.terminationHandler = { [weak self] proc in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            let rest = out.fileHandleForReading.readDataToEndOfFile()
            DispatchQueue.main.async {
                guard let self else { return }
                self.consume(rest)
                self.finished(status: proc.terminationStatus, reason: proc.terminationReason)
            }
        }
        do { try p.run(); process = p } catch { fail("Could not start the transcription engine: \(error.localizedDescription)") }
    }

    func cancel() {
        process?.terminate()
        process = nil
        phase = .idle
        status = ""
        cleanupWorkDir()
    }

    private func consume(_ d: Data) {
        guard !d.isEmpty else { return }
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            handle(type, obj)
        }
    }

    private func handle(_ type: String, _ o: [String: Any]) {
        guard phase == .working else { return }
        switch type {
        case "status":
            status = o["message"] as? String ?? status
        case "progress":
            let stage = o["stage"] as? String ?? ""
            let f = o["fraction"] as? Double ?? 0
            if stage == "transcribe" && transcribeStartedAt == nil { transcribeStartedAt = Date() }
            // Extraction is shown as the first 5% of the bar, transcription as the rest.
            fraction = stage == "extract" ? f * 0.05 : 0.05 + f * 0.95
            status = o["message"] as? String ?? status
        case "segment":
            lastLine = o["text"] as? String ?? ""
        case "done":
            gotTerminalEvent = true
            txtURL = (o["txt"] as? String).map { URL(fileURLWithPath: $0) }
            srtURL = (o["srt"] as? String).map { URL(fileURLWithPath: $0) }
            summary = o["summary"] as? String ?? ""
            warnings = o["warnings"] as? [String] ?? []
            transcript = txtURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            fraction = 1
            phase = .done
        case "error":
            gotTerminalEvent = true
            fail(o["message"] as? String ?? "Unknown error")
        default: break
        }
    }

    private func finished(status code: Int32, reason: Process.TerminationReason) {
        process = nil
        guard phase == .working else { return }
        if !gotTerminalEvent {
            let tail = String(data: stderrData.suffix(1500), encoding: .utf8) ?? ""
            fail("The transcription engine stopped unexpectedly (exit \(code)). The transcript is incomplete, so nothing was produced.\n\(tail)")
        }
    }

    private func fail(_ message: String) {
        errorText = message
        phase = .failed
        status = ""
    }

    func export() {
        guard let txt = txtURL, let srt = srtURL, let src = sourceURL else { return }
        let panel = NSSavePanel()
        panel.title = "Export Transcript"
        panel.message = "Saves a .txt transcript and a matching .srt subtitle file."
        panel.nameFieldStringValue = src.deletingPathExtension().lastPathComponent + ".txt"
        panel.allowedContentTypes = [.plainText]
        panel.directoryURL = src.deletingLastPathComponent()
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let destSrt = dest.deletingPathExtension().appendingPathExtension("srt")
        do {
            for (from, to) in [(txt, dest), (srt, destSrt)] {
                if FileManager.default.fileExists(atPath: to.path) { try FileManager.default.removeItem(at: to) }
                try FileManager.default.copyItem(at: from, to: to)
            }
            exportMessage = "Saved \(dest.lastPathComponent) and \(destSrt.lastPathComponent)"
        } catch {
            exportMessage = "Export failed: \(error.localizedDescription)"
        }
    }

    func cleanupWorkDir() {
        if let w = workDir { try? FileManager.default.removeItem(at: w) }
        workDir = nil; txtURL = nil; srtURL = nil
    }
}

struct ContentView: View {
    @ObservedObject private var t = Transcriber.shared
    @State private var hovering = false
    @State private var tick = Date()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var quality: Quality { t.quality }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Picker("Model", selection: $t.qualityID) {
                    ForEach(qualities) { q in
                        Text(q.label + (t.modelInstalled(q) ? "" : " (not installed)")).tag(q.id)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(t.phase == .working)
                .frame(maxWidth: 320)
                Spacer()
                Label("Offline", systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
                    .help("Transcription runs on this Mac with network access blocked.")
            }
            Text(quality.note).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            switch t.phase {
            case .idle, .failed:
                dropZone
                if t.phase == .failed {
                    ScrollView {
                        Text(t.errorText).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 120)
                }
            case .working:
                working
            case .done:
                doneView
            }
        }
        .padding(18)
        .frame(minWidth: 520, minHeight: 440)
        .onReceive(timer) { tick = $0 }
    }

    var dropZone: some View {
        RoundedRectangle(cornerRadius: 14)
            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8]))
            .foregroundStyle(hovering ? Color.accentColor : Color.secondary.opacity(0.6))
            .background(RoundedRectangle(cornerRadius: 14).fill(hovering ? Color.accentColor.opacity(0.08) : Color.clear))
            .overlay(
                VStack(spacing: 10) {
                    Image(systemName: "waveform.badge.plus").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text("Drop a video or audio file here").font(.title3)
                    Text("MP4 · MOV · MKV · AVI · MP3 · WAV · M4A").font(.caption).foregroundStyle(.secondary)
                    Button("Choose File…", action: browse).controlSize(.large).padding(.top, 4)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onDrop(of: [.fileURL], isTargeted: $hovering) { providers in
                guard let p = providers.first else { return false }
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { t.start(url, quality: quality) }
                }
                return true
            }
    }

    var working: some View {
        VStack(spacing: 12) {
            Spacer()
            Text(t.fileName).font(.headline).lineLimit(1).truncationMode(.middle)
            ProgressView(value: t.fraction).progressViewStyle(.linear)
            HStack {
                Text(t.status).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text("\(Int(t.fraction * 100))%  \(t.eta)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    .id(tick)
            }
            Text(t.lastLine.isEmpty ? " " : "“\(t.lastLine)”").font(.callout).italic()
                .lineLimit(2).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            Button("Cancel", role: .cancel) { t.cancel() }
            Spacer()
        }
    }

    var doneView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t.fileName).font(.headline).lineLimit(1).truncationMode(.middle)
            Text(t.summary).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            ForEach(t.warnings, id: \.self) { Text("⚠️ " + $0).font(.caption).foregroundStyle(.orange) }
            TextEditor(text: .constant(t.transcript))
                .font(.system(.body, design: .monospaced))
                .border(Color.secondary.opacity(0.3))
            HStack {
                Button("New File") { t.cleanupWorkDir(); t.phase = .idle }
                Spacer()
                if !t.exportMessage.isEmpty { Text(t.exportMessage).font(.caption).foregroundStyle(.secondary) }
                Button("Export TXT + SRT…") { t.export() }.keyboardShortcut("s").buttonStyle(.borderedProminent)
            }
        }
    }

    func browse() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url { t.start(url, quality: quality) }
    }
}

// Files dropped on the Dock icon or opened with "Open With → Local Transcriber".
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        let t = Transcriber.shared
        t.start(url, quality: t.quality)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct LocalTranscriberApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        WindowGroup("Local Transcriber") { ContentView() }
            .windowResizability(.contentMinSize)
            .commands { CommandGroup(replacing: .newItem) {} }
    }
}
