import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Formats

enum Format: String, CaseIterable, Identifiable {
    case mp3, wav, m4a, aac, flac, ogg, opus, aiff

    var id: String { rawValue }
    var ext: String { rawValue }

    var args: [String] {
        switch self {
        case .mp3:  return ["-codec:a", "libmp3lame", "-q:a", "2"]
        case .wav:  return ["-codec:a", "pcm_s16le"]
        case .m4a:  return ["-codec:a", "aac", "-b:a", "256k"]
        case .aac:  return ["-codec:a", "aac", "-b:a", "256k", "-f", "adts"]
        case .flac: return ["-codec:a", "flac"]
        case .ogg:  return ["-codec:a", "libvorbis", "-q:a", "5"]
        case .opus: return ["-codec:a", "libopus", "-b:a", "128k"]
        case .aiff: return ["-codec:a", "pcm_s16be"]
        }
    }
}

// MARK: - Job

struct Job: Identifiable {
    enum Status {
        case waiting
        case running
        case done(URL)
        case failed(String)
    }

    let id = UUID()
    let url: URL
    let format: Format
    var progress: Double = 0
    var status: Status = .waiting

    var isWaiting: Bool {
        if case .waiting = status { return true }
        return false
    }
}

// MARK: - ffmpeg runner (bundled binary, 100% offline)

enum FFmpegError: LocalizedError {
    case missing
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .missing: return "ffmpeg not found inside the app bundle"
        case .failed(let log): return log.isEmpty ? "ffmpeg failed" : log
        }
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var _duration = 0.0
    private var _log = ""

    var duration: Double { lock.lock(); defer { lock.unlock() }; return _duration }
    var tail: String { lock.lock(); defer { lock.unlock() }; return String(_log.suffix(300)) }

    func ingest(_ s: String) {
        lock.lock(); defer { lock.unlock() }
        _log += s
        if _duration == 0, let r = s.range(of: "Duration: ") {
            let parts = s[r.upperBound...].prefix(11).split(separator: ":")
            if parts.count == 3,
               let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) {
                _duration = h * 3600 + m * 60 + sec
            }
        }
    }
}

enum FFmpeg {
    static func run(input: URL, output: URL, format: Format,
                    onProgress: @escaping (Double) -> Void) async throws {
        guard let bin = Bundle.main.url(forResource: "ffmpeg", withExtension: nil) else {
            throw FFmpegError.missing
        }

        let p = Process()
        p.executableURL = bin
        p.arguments = ["-nostdin", "-hide_banner", "-y",
                       "-i", input.path,
                       "-vn", "-map_metadata", "0"]
            + format.args
            + ["-progress", "pipe:1", "-nostats", output.path]

        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        p.standardInput = FileHandle.nullDevice

        let box = Box()

        errPipe.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            box.ingest(String(decoding: data, as: UTF8.self))
        }

        outPipe.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self)
            for line in text.split(separator: "\n") where line.hasPrefix("out_time_us=") {
                if let us = Double(line.dropFirst(12)), box.duration > 0 {
                    onProgress(min(us / 1_000_000 / box.duration, 1))
                }
            }
        }

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            p.terminationHandler = { proc in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                if proc.terminationStatus == 0 {
                    c.resume()
                } else {
                    c.resume(throwing: FFmpegError.failed(box.tail))
                }
            }
            do { try p.run() } catch { c.resume(throwing: error) }
        }
    }
}

// MARK: - View model

@MainActor
final class ConverterModel: ObservableObject {
    @Published var jobs: [Job] = []
    @Published var format: Format = .mp3
    private var busy = false

    func add(_ urls: [URL]) {
        jobs += urls.map { Job(url: $0, format: format) }
        if !busy { Task { await runQueue() } }
    }

    func clearFinished() {
        jobs.removeAll { job in
            switch job.status {
            case .done, .failed: return true
            default: return false
            }
        }
    }

    private func runQueue() async {
        busy = true
        while let i = jobs.firstIndex(where: { $0.isWaiting }) {
            let job = jobs[i]
            jobs[i].status = .running
            let out = outputURL(for: job.url, format: job.format)
            do {
                try await FFmpeg.run(input: job.url, output: out, format: job.format) { [weak self] p in
                    Task { @MainActor in self?.update(job.id) { $0.progress = p } }
                }
                update(job.id) { $0.progress = 1; $0.status = .done(out) }
            } catch {
                update(job.id) { $0.status = .failed(error.localizedDescription) }
            }
        }
        busy = false
    }

    private func update(_ id: UUID, _ change: (inout Job) -> Void) {
        if let i = jobs.firstIndex(where: { $0.id == id }) { change(&jobs[i]) }
    }

    private func outputURL(for input: URL, format: Format) -> URL {
        let dir = input.deletingLastPathComponent()
        let base = input.deletingPathExtension().lastPathComponent
        var out = dir.appendingPathComponent(base).appendingPathExtension(format.ext)
        var n = 1
        while FileManager.default.fileExists(atPath: out.path) {
            out = dir.appendingPathComponent("\(base) (\(n))").appendingPathExtension(format.ext)
            n += 1
        }
        return out
    }
}

// MARK: - UI

@main
struct WavyApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 480, minHeight: 440)
        }
    }
}

struct ContentView: View {
    @StateObject private var model = ConverterModel()
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 14) {
            dropZone

            Picker("Convert to", selection: $model.format) {
                ForEach(Format.allCases) { f in
                    Text(f.ext.uppercased()).tag(f)
                }
            }
            .pickerStyle(.segmented)

            List(model.jobs) { job in
                JobRow(job: job)
            }
            .frame(minHeight: 160)

            HStack {
                Text("Fully offline. Files never leave your Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear finished") { model.clearFinished() }
            }
        }
        .padding(16)
    }

    private var dropZone: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(hovering ? Color.accentColor : Color.secondary,
                              style: StrokeStyle(lineWidth: 2, dash: [8]))
            VStack(spacing: 8) {
                Image(systemName: "arrow.down.doc")
                    .font(.system(size: 30))
                Text("Drop audio / video files here")
                Button("Choose files…", action: pick)
            }
        }
        .frame(height: 140)
        .onDrop(of: [UTType.fileURL], isTargeted: $hovering) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in model.add([url]) } }
                }
            }
            return true
        }
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .movie, .audiovisualContent]
        if panel.runModal() == .OK { model.add(panel.urls) }
    }
}

struct JobRow: View {
    let job: Job

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(job.url.lastPathComponent)  →  \(job.format.ext.uppercased())")
                    .lineLimit(1)
                switch job.status {
                case .waiting:
                    Text("waiting").font(.caption).foregroundStyle(.secondary)
                case .running:
                    ProgressView(value: job.progress)
                case .done:
                    Text("done").font(.caption).foregroundStyle(.green)
                case .failed(let message):
                    Text(message).font(.caption).foregroundStyle(.red).lineLimit(3)
                }
            }
            Spacer()
            if case .done(let url) = job.status {
                Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
        .padding(.vertical, 2)
    }
}
