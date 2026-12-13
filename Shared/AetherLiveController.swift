// Sources/AetherLiveController.swift
//
// Live TV playback through AetherEngine (github.com/superuser404notfound/AetherEngine). It demuxes
// the tvheadend MPEG-TS stream with FFmpeg, decodes MPEG-2 in software (VideoToolbox has no MPEG-2
// decoder), deinterlaces, and draws through AVSampleBufferDisplayLayer with an
// AVSampleBufferAudioRenderer on a render synchronizer.
//
// It plays the plain HTTP stream: the engine's FFmpeg has no network stack and reads through
// URLSession. Timeshift is the engine's own client-side DVR window, not tvheadend's, and the
// banner's scrubber space maps onto it:
//   time     = seconds since the oldest buffered position
//   duration = size of the window, so duration - time = seconds behind live
import AetherEngine
import Combine
import CoreGraphics
import Foundation

enum LiveConnectionState: Equatable {
    case connecting
    case live
    case failed(String)
}

final class AetherLiveController: ObservableObject {
    /// nil only if the engine could not be created; `state` then carries the reason.
    let engine: AetherEngine?

    @Published private(set) var state: LiveConnectionState = .connecting
    @Published private(set) var isPlaying = false
    @Published private(set) var videoSize: CGSize = .zero
    /// Scrubber space: 0 = oldest buffered, duration = live edge.
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var isLive = true
    /// Set while paused so the banner can show a ticking "behind live" counter.
    @Published private(set) var pausedAt: Date?
    @Published private(set) var captionsOn = Captions.enabled
    /// The caption line to draw right now, if any.
    @Published private(set) var captionText: String?
    /// Seconds from `connect` to the first picture, for the stats overlay.
    @Published private(set) var firstFrameSeconds: TimeInterval?
    @Published private(set) var retunes = 0
    /// Scrub stills, only while playing an in-progress recording: the extractor reads the recording's
    /// file, the one part of the rewind buffer that exists outside the engine. Plain live has none,
    /// because the engine's DVR ring can't be read back. nil until the load succeeds.
    @Published private(set) var thumbnails: ClientSideThumbnailProvider?
    /// Whether the scrub still should be on screen: a press is in flight or just landed.
    @Published private(set) var isScrubbing = false
    /// The window length when the pause began. The engine may or may not keep growing the window
    /// while paused, so the banner takes the larger of that and the wall-clock estimate.
    private(set) var durationAtPause: TimeInterval = 0

    var failure: String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    // The DVR window the engine spools. Bounds disk use, not memory.
    private let dvrWindowSeconds = 600.0
    private let maxRetunes = 3

    private var channel: Channel?
    /// A recording of this channel still being made: the session reads it from its first byte, so the
    /// whole recording is the rewind buffer (see `GrowingRecordingReader`).
    private var recording: DVR.Entry?
    private var startAtBeginning = false
    private var seekedToBeginning = false
    /// The reader has delivered everything recorded so far. Until then the ring is still filling
    /// from the file, far faster than real time.
    private var recordingLoaded = false
    private var started = false
    private var loadStarted = Date()
    private var loadTask: Task<Void, Never>?
    private var pendingSeekWork: DispatchWorkItem?
    // After a scrub press, show the requested position instead of the player's (stale until the
    // seek lands) so held presses accumulate.
    private var holdDisplayUntil = Date.distantPast
    private var captions: AetherCaptionPresenter?
    private var cancellables = Set<AnyCancellable>()

    /// Owned here, not by the provider: this is the only caller of `shutdown()`.
    private var extractor: FrameExtractor?
    /// The PTS the extractor decodes for the file's position 0, the fallback when the clock can't pair
    /// the source axis against the session (see `AetherRecordingController.stillSourceOffset`).
    private var stillSourceOffset: TimeInterval?
    private var stillProbeCancellation: ProbeCancellation?
    /// The session zero on the source axis, held once learned (see
    /// `AetherRecordingController.heldSessionZero`).
    private var heldSessionZero: TimeInterval?
    /// Clears `isScrubbing` once presses stop. A timer, not the clock tick: the clock doesn't publish
    /// while paused, and the still has to go away then too.
    private var scrubStillWork: DispatchWorkItem?
    /// How long the still stays up after the last press: the press window plus the landing tail the
    /// recording player uses (`previewWindow` + `landedStillTail`).
    private static let scrubStillSeconds: TimeInterval = 1.4

    init() {
        var created: AetherEngine?
        var failure: String?
        do {
            created = try AetherEngine()
        } catch {
            failure = "Could not start AetherEngine: \(error)"
        }
        engine = created
        if let created { bind(created) }
        if let failure { state = .failed(failure) }
    }

    deinit { loadTask?.cancel() }

    // MARK: control

    func connect(channel: Channel, recording: DVR.Entry? = nil, startAtBeginning: Bool = false) {
        guard !started else { return }
        started = true
        self.channel = channel
        self.recording = recording
        self.startAtBeginning = startAtBeginning
        seekedToBeginning = false
        recordingLoaded = false
        retunes = 0
        load()
    }

    func disconnect() {
        started = false
        loadTask?.cancel()
        pendingSeekWork?.cancel()
        lastSeekIssuedAt = Date.distantPast
        engine?.stop()
        teardownStills()
    }

    func togglePlayPause() {
        guard let engine else { return }
        // Assigned, not toggled: pause()/play() publish the engine state synchronously, and the
        // state sink has already updated isPlaying by the time they return.
        if isPlaying {
            engine.pause()
            durationAtPause = duration
            pausedAt = Date()
            isPlaying = false
        } else {
            engine.play()
            pausedAt = nil
            isPlaying = true
        }
    }

    /// How often a scrub may restart the pipeline: a held direction calls `seek(to:)` several times a
    /// second, and a trailing debounce alone issues nothing until the press stops. Same contract as
    /// `AetherRecordingController.burstSeekCadence`.
    private static let burstSeekCadence: TimeInterval = 0.5
    private var lastSeekIssuedAt = Date.distantPast

    /// `time` is in scrubber space. Leading edge while a burst is still going, trailing debounce
    /// otherwise, so a single press lands and a held one keeps the picture moving.
    func seek(to time: TimeInterval) {
        pendingSeekWork?.cancel()
        currentTime = time
        holdDisplayUntil = Date().addingTimeInterval(2)
        showScrubStill()

        let gap = Date().timeIntervalSince(lastSeekIssuedAt)
        if gap >= Self.burstSeekCadence {
            lastSeekIssuedAt = Date()
            performSeek(to: time)
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.performSeek(to: time) }
        pendingSeekWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (Self.burstSeekCadence - gap), execute: work)
    }

    func goLive() {
        guard let engine else { return }
        pendingSeekWork?.cancel()
        lastSeekIssuedAt = Date.distantPast
        holdDisplayUntil = .distantPast
        let wasPaused = pausedAt != nil || !isPlaying
        pausedAt = nil
        isPlaying = true
        Task {
            await engine.seekToLiveEdge()
            if wasPaused { engine.play() }
        }
    }

    func toggleCaptions() {
        captionsOn.toggle()
        Captions.enabled = captionsOn
        captions?.setOn(captionsOn)
    }

    // MARK: loading

    private func load() {
        guard let engine, let channel else { return }
        if let recording {
            loadRecording(recording, channel: channel, engine: engine)
            return
        }
        guard let request = PlaybackRequest(TVHClient.sharedInstance.streamURL(for: channel)) else {
            state = .failed("Could not build a stream URL for this channel.")
            return
        }
        state = .connecting
        firstFrameSeconds = nil
        loadStarted = Date()
        isPlaying = true
        pausedAt = nil
        let window = dvrWindowSeconds
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            do {
                try await engine.load(
                    url: request.url,
                    options: LoadOptions(httpHeaders: request.headers, isLive: true, dvrWindowSeconds: window))
            } catch is CancellationError {
                // Leaving the screen cancels the load.
            } catch {
                self?.state = .failed(String(describing: error))
            }
        }
    }

    /// A live session fed by the recording from its first byte, then the channel live once it stops.
    private func loadRecording(_ recording: DVR.Entry, channel: Channel, engine: AetherEngine) {
        let client = TVHClient.sharedInstance
        guard let file = PlaybackRequest(client.recordingURL(for: recording)),
              let live = PlaybackRequest(client.streamURL(for: channel)) else {
            state = .failed("Could not build a playback URL for this recording.")
            return
        }
        let uuid = recording.id
        let reader = GrowingRecordingReader(
            fileURL: file.url, liveURL: live.url, headers: file.headers,
            stillRecording: { reply in
                DispatchQueue.main.async {
                    TVHClient.sharedInstance.fetchUpcomingDVREntries { result in
                        switch result {
                        case .success(let entries):
                            reply(entries.first { $0.id == uuid }?.isRecording ?? false)
                        case .failure:
                            reply(nil)
                        }
                    }
                }
            },
            onCaughtUp: { [weak self] in
                DispatchQueue.main.async { self?.recordingCaughtUp() }
            })
        state = .connecting
        firstFrameSeconds = nil
        loadStarted = Date()
        isPlaying = true
        pausedAt = nil
        // Room for the whole recording and an hour past it. The bytes, not the seconds, are the real
        // bound: an explicit budget lifts the engine's 2 GiB default (about 50 minutes of broadcast
        // MPEG-2), still within a quarter of the free space.
        let length = max(recording.stop, Date()).timeIntervalSince(recording.start)
        var options = LoadOptions(isLive: true, dvrWindowSeconds: max(length + 3600, dvrWindowSeconds))
        options.liveDVRByteBudget = Int.max
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            do {
                try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options)
                await self?.prepareStills(file: file)
            } catch is CancellationError {
            } catch {
                self?.state = .failed(String(describing: error))
            }
        }
    }

    /// The reader has delivered everything recorded so far, so the ring reaches the live edge.
    private func recordingCaughtUp() {
        guard started, recording != nil else { return }
        recordingLoaded = true
        guard !startAtBeginning else { return }
        EngineLog.emit("[Recording] caught up with the recording; going live")
        goLive()
    }

    /// The engine parks a live session it cannot revive, and only a fresh load recovers it. Bounded,
    /// or a permanently dead channel would turn into a retune loop.
    private func retune() {
        guard started else { return }
        guard retunes < maxRetunes else {
            state = .failed("Stream lost; retried \(maxRetunes) times.")
            return
        }
        retunes += 1
        // A recording session that lost its source starts over as plain live: the buffer is gone.
        recording = nil
        teardownStills()
        load()
    }

    // MARK: scrub stills

    /// Stills come from the recording's file rather than the session's reader. `GrowingRecordingReader`
    /// is forward-only and switches to the live stream, so the engine can't clone it, while the file
    /// serves Range requests like a finished recording. The file grows as it records: a position past
    /// what the extractor saw when it opened comes back nil until its idle close reopens it, and the
    /// provider keeps the last still up meanwhile.
    @MainActor
    private func prepareStills(file: PlaybackRequest) async {
        guard let engine, recording != nil, extractor == nil else { return }
        let ext = engine.makeFrameExtractor(url: file.url, httpHeaders: file.headers)
        let cancellation = ProbeCancellation()
        stillProbeCancellation = cancellation
        var origin: TimeInterval?
        for attempt in 1...3 {
            origin = await AetherRecordingController.probeSourceOrigin(extractor: ext, cancellation: cancellation)
            if origin != nil { break }
            EngineLog.emit("[ScrubStill] live source axis origin probe \(attempt) failed")
        }
        // Torn down while probing: leaving the screen or a retune got here first.
        guard started, recording != nil, !cancellation.isCancelled else {
            Task { await ext.shutdown() }
            return
        }
        await ext.prewarm()
        extractor = ext
        stillSourceOffset = origin
        if let origin {
            EngineLog.emit("[ScrubStill] live source axis origin \(Int(origin))s")
        }
        thumbnails = ClientSideThumbnailProvider(extractor: ext, maxWidth: ScrubStillCell.decodeWidth) {
            [weak self] position in self?.sourceSeconds(for: position)
        }
    }

    /// Which source-axis frame the file holds at a scrubber position. Scrubber 0 is the oldest buffered
    /// position, which is the recording's first byte because the ring was filled from it. Same pairing
    /// as `AetherRecordingController.sourceSeconds(for:)`: `sourceTime - clock.currentTime` is the
    /// session zero, and the scrubber is offset from the session axis by the DVR range's lower bound.
    private func sourceSeconds(for position: TimeInterval) -> TimeInterval? {
        guard let engine else { return nil }
        let lower = engine.clock.seekableLiveRange?.lowerBound ?? 0
        let measured = engine.sourceTime - engine.clock.currentTime
        if engine.sourceTimeFollowsPicture, measured.isFinite, measured > 0,
           measured >= (heldSessionZero ?? 0) {
            heldSessionZero = measured
            return measured + lower + position
        }
        if let held = heldSessionZero { return held + lower + position }
        return stillSourceOffset.map { position + $0 }
    }

    private func showScrubStill() {
        guard thumbnails != nil else { return }
        if !isScrubbing { isScrubbing = true }
        scrubStillWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.isScrubbing = false }
        scrubStillWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scrubStillSeconds, execute: work)
    }

    private func teardownStills() {
        scrubStillWork?.cancel()
        scrubStillWork = nil
        isScrubbing = false
        // The provider stops asking; the extractor is ours to tear down.
        if let provider = thumbnails {
            thumbnails = nil
            provider.stop()
        }
        if let ext = extractor {
            extractor = nil
            Task { await ext.shutdown() }
        }
        stillProbeCancellation?.cancel()
        stillProbeCancellation = nil
        stillSourceOffset = nil
        heldSessionZero = nil
    }

    private func performSeek(to time: TimeInterval) {
        guard let engine else { return }
        // A seek while paused must also resume, otherwise nothing plays at the new position.
        let wasPaused = pausedAt != nil || !isPlaying
        pausedAt = nil
        isPlaying = true
        currentTime = time
        let lower = engine.clock.seekableLiveRange?.lowerBound ?? 0
        let nearLive = duration - time < 3
        Task {
            if nearLive {
                await engine.seekToLiveEdge()
            } else {
                await engine.seek(to: lower + time)
            }
            if wasPaused { engine.play() }
        }
    }

    // MARK: engine -> published state

    private func bind(_ engine: AetherEngine) {
        engine.$state
            .sink { [weak self] in self?.engineStateChanged($0) }
            .store(in: &cancellables)

        // The engine's clock ticks ~10 Hz; the scrubber and counters need far less.
        let clock = engine.clock
        Publishers.CombineLatest4(clock.$currentTime, clock.$seekableLiveRange, clock.$isAtLiveEdge, clock.$behindLiveSeconds)
            .throttle(for: .milliseconds(250), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] time, range, atEdge, _ in self?.refreshClock(time: time, range: range, atEdge: atEdge) }
            .store(in: &cancellables)

        Publishers.CombineLatest(engine.$sourceVideoWidth, engine.$sourceVideoHeight)
            .map { CGSize(width: Int($0), height: Int($1)) }
            .removeDuplicates()
            .sink { [weak self] in self?.videoSize = $0 }
            .store(in: &cancellables)

        engine.$hasFirstFrameReadyForDisplay
            .removeDuplicates()
            .sink { [weak self] ready in
                guard let self, ready, firstFrameSeconds == nil else { return }
                firstFrameSeconds = Date().timeIntervalSince(loadStarted)
                state = .live
                if recording != nil, startAtBeginning, !seekedToBeginning {
                    seekedToBeginning = true
                    seek(to: 0)
                }
            }
            .store(in: &cancellables)

        captions = AetherCaptionPresenter(engine: engine, isOn: captionsOn) { [weak self] in self?.captionText = $0 }

        engine.liveSourceReset
            .sink { [weak self] in self?.retune() }
            .store(in: &cancellables)
    }

    private func engineStateChanged(_ engineState: PlaybackState) {
        switch engineState {
        case .playing: isPlaying = true
        case .paused: isPlaying = false
        case .error(let message):
            state = .failed(message)
            isPlaying = false
        default: break
        }
    }

    private func refreshClock(time: Double, range: ClosedRange<Double>?, atEdge: Bool) {
        let lower = range?.lowerBound ?? 0
        let upper = range?.upperBound ?? max(time, 0)
        duration = max(upper - lower, 0)
        // While the recording is still pouring in, the ring is a fraction of it and growing by the
        // second: show the recording's real length so the playhead doesn't slide backwards.
        if let recording, !recordingLoaded {
            duration = max(duration, Date().timeIntervalSince(recording.startReal ?? recording.start))
        }
        if Date() >= holdDisplayUntil {
            currentTime = min(max(time - lower, 0), duration)
        }
        isLive = pausedAt == nil && atEdge
    }
}
