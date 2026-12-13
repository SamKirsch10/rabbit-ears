// Shared/RecordingDurations.swift
import AetherEngine
import Combine
import Foundation

/// How long finished recordings really are, read from their files. tvheadend only reports the scheduled
/// window (padding included), which is wrong for a recording started late or stopped early.
@MainActor
final class RecordingDurations: ObservableObject {
    static let shared = RecordingDurations()

    private static let maxConcurrentProbes = 10

    @Published private(set) var seconds: [String: TimeInterval]
    private var attempted = Set<String>()
    private var persistWork: DispatchWorkItem?
    private let cacheURL: URL?

    // Dedicated queue so synchronous FFmpeg demux probes never block Swift's cooperative thread pool.
    private let probeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "site.kirsch.RabbitEars.RecordingDurations"
        queue.maxConcurrentOperationCount = maxConcurrentProbes
        queue.qualityOfService = .utility
        return queue
    }()

    private init() {
        let url = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("recording-durations.json")
        cacheURL = url
        if let url,
           let data = try? Data(contentsOf: url),
           let cached = try? JSONDecoder().decode([String: TimeInterval].self, from: data) {
            seconds = cached
        } else {
            seconds = [:]
        }
    }

    /// The file's length, once probed; nil before that, or for a recording that isn't finished.
    func duration(of entry: DVR.Entry) -> TimeInterval? {
        seconds[Self.key(entry)]
    }

    /// Probes a finished recording's file once (again only if its size changes). Recordings that are
    /// still being written or failed (`completedError`) are skipped.
    func load(_ entry: DVR.Entry) {
        let key = Self.key(entry)
        guard entry.isFinished,
              entry.schedStatus != "completedError",
              seconds[key] == nil,
              !attempted.contains(key),
              let request = PlaybackRequest(TVHClient.sharedInstance.recordingURL(for: entry)) else { return }
        attempted.insert(key)
        let url = request.url
        let headers = request.headers
        probeQueue.addOperation {
            // Demux-only: reads the container's timing, no decoders, no playback session.
            let duration = try? AetherEngine.probe(url: url, options: LoadOptions(httpHeaders: headers)).durationSeconds
            Task { @MainActor [weak self] in
                guard let self, let duration, duration > 0 else { return }
                self.seconds[key] = duration
                self.schedulePersist()
            }
        }
    }

    /// "1h 5m" / "15m" for list rows: the file's real length once a finished recording has been probed,
    /// the scheduled length for one still to come or in progress, nil while that probe is outstanding.
    func lengthText(of entry: DVR.Entry) -> String? {
        let length: TimeInterval
        if entry.isFinished {
            guard let probed = duration(of: entry) else { return nil }
            length = probed
        } else {
            length = entry.stop.timeIntervalSince(entry.start)
        }
        let minutes = Int((length / 60).rounded())
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    private func schedulePersist() {
        guard let cacheURL else { return }
        persistWork?.cancel()
        let snapshot = seconds
        let work = DispatchWorkItem {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: cacheURL, options: .atomic)
        }
        persistWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private static func key(_ entry: DVR.Entry) -> String {
        "\(entry.id)|\(entry.filesize ?? 0)"
    }
}
