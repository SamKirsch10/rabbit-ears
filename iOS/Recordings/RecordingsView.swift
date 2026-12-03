// iOS/Recordings/RecordingsView.swift
import SwiftUI

/// The server's DVR entries, as on tvOS: upcoming ones soonest first, then recordings newest first.
/// Tap a recording to play it, or an upcoming one to cancel it; swipe or long-press to delete or cancel.
struct RecordingsView: View {
    private let client = TVHClient.sharedInstance
    @State private var entries: [DVR.Entry] = []
    @State private var loading = true
    @State private var error: String?
    @State private var playing: DVR.Entry?
    @State private var pendingDelete: DVR.Entry?
    @State private var pendingCancel: DVR.Entry?
    // A recording in progress: start from its beginning, or go to live?
    @State private var pendingChoice: DVR.Entry?
    @State private var liveError: String?
    @State private var live: LivePlayback?
    @State private var deleteError: String?

    var body: some View {
        Group {
            if loading && entries.isEmpty {
                ProgressView("Loading...")
            } else if let error, entries.isEmpty {
                ContentUnavailableView("Couldn't Load Recordings",
                                       systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else if entries.isEmpty {
                ContentUnavailableView("No Recordings", systemImage: "recordingtape")
            } else {
                List {
                    let upcoming = entries.filter(\.isScheduled).sorted { $0.start < $1.start }
                    let recorded = entries.filter { !$0.isScheduled }.sorted { $0.start > $1.start }
                    if !upcoming.isEmpty {
                        Section("Upcoming") {
                            ForEach(upcoming) { entry in
                                Button { pendingCancel = entry } label: { RecordingRow(entry: entry) }
                                    .foregroundStyle(.primary)
                                    .listRowBackground(Color.clear)
                                    .swipeActions(allowsFullSwipe: false) {
                                        Button { pendingCancel = entry } label: {
                                            Label("Cancel", systemImage: "xmark.circle")
                                        }
                                        .tint(.red)
                                    }
                                    .contextMenu {
                                        Button("Cancel Recording", systemImage: "xmark.circle", role: .destructive) {
                                            pendingCancel = entry
                                        }
                                    }
                            }
                        }
                    }
                    if !recorded.isEmpty {
                        Section("Recordings") {
                            ForEach(recorded) { entry in
                                Button {
                                    if entry.isRecording { pendingChoice = entry } else { playing = entry }
                                } label: {
                                    RecordingRow(entry: entry)
                                }
                                .foregroundStyle(.primary)
                                .listRowBackground(Color.clear)
                                .swipeActions(allowsFullSwipe: false) {
                                    Button { pendingDelete = entry } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                    .tint(.red)
                                }
                                .contextMenu {
                                    Button("Delete Recording", systemImage: "trash", role: .destructive) { pendingDelete = entry }
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(guideBackground.ignoresSafeArea())
        .refreshable { await load() }
        .navigationTitle("DVR")
        .fullScreenCover(item: $playing) { entry in
            RecordingPlayerView(entry: entry)
        }
        .fullScreenCover(item: $live) { playback in
            LiveTVPlayerView(channel: playback.channel, recording: playback.recording,
                             startAtBeginning: playback.startAtBeginning)
        }
        .task { await load() }
        .alert(
            "Delete recording?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { entry in
            Button("Delete", role: .destructive) { delete(entry) }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("\"\(entry.title)\" and its video file will be removed from the server.")
        }
        .alert(
            "Cancel scheduled recording?",
            isPresented: Binding(get: { pendingCancel != nil }, set: { if !$0 { pendingCancel = nil } }),
            presenting: pendingCancel
        ) { entry in
            Button("Cancel Recording", role: .destructive) { cancel(entry) }
            Button("Keep", role: .cancel) {}
        } message: { entry in
            Text("\"\(entry.title)\" won't be recorded.")
        }
        .alert(
            "This is being recorded",
            isPresented: Binding(get: { pendingChoice != nil }, set: { if !$0 { pendingChoice = nil } }),
            presenting: pendingChoice
        ) { entry in
            Button("Start from Beginning") { watchLive(entry, fromStart: true) }
            Button("Go to Live") { watchLive(entry, fromStart: false) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Do you want to start from the beginning or go to Live?")
        }
        .alert(
            "Couldn't open Live",
            isPresented: Binding(get: { liveError != nil }, set: { if !$0 { liveError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(liveError ?? "")
        }
        .alert(
            "Couldn't delete",
            isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
    }

    /// A recording still being made plays in the live view, with the recording so far as its rewind buffer.
    private func watchLive(_ entry: DVR.Entry, fromStart: Bool) {
        guard let channelID = entry.channel else {
            liveError = "This recording doesn't say which channel it's from."
            return
        }
        client.fetchChannel(uuid: channelID) { result in
            switch result {
            case .success(let channel?):
                live = LivePlayback(channel: channel, recording: entry, startAtBeginning: fromStart)
            case .success(nil):
                liveError = "Couldn't find this recording's channel."
            case .failure(let err):
                liveError = err.localizedDescription
            }
        }
    }

    private func delete(_ entry: DVR.Entry) {
        client.deleteRecording(uuid: entry.id) { result in
            switch result {
            case .success:
                withAnimation { entries.removeAll { $0.id == entry.id } }
            case .failure(let err):
                deleteError = err.localizedDescription
            }
        }
    }

    private func cancel(_ entry: DVR.Entry) {
        client.stopRecording(uuid: entry.id, isRunning: false) { result in
            switch result {
            case .success:
                withAnimation { entries.removeAll { $0.id == entry.id } }
            case .failure(let err):
                deleteError = err.localizedDescription
            }
        }
    }

    private func load() async {
        client.reloadConfiguration()
        let result = await withCheckedContinuation { continuation in
            client.fetchDVREntries { continuation.resume(returning: $0) }
        }
        loading = false
        switch result {
        case .success(let list):
            error = nil
            entries = list
        case .failure(let err):
            error = err.localizedDescription
        }
    }
}

private let recordingDayFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "EEE, MMM d"
    return f
}()

private struct RecordingRow: View {
    let entry: DVR.Entry

    @ObservedObject private var durations = RecordingDurations.shared

    // The show's slot, then how long the recording really is (see RecordingDurations).
    private var whenText: String {
        let slot = "\(recordingDayFormatter.string(from: entry.start)) · "
            + "\(entry.start.formatted(date: .omitted, time: .shortened)) – "
            + "\(entry.stop.formatted(date: .omitted, time: .shortened))"
        guard let length = durations.lengthText(of: entry) else { return slot }
        return slot + " · \(length)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.title)
                .font(.headline)
                .lineLimit(1)
            Text(whenText)
                .font(.caption.weight(.semibold))
                .foregroundStyle(guideAccent)
            if !entry.description.isEmpty {
                Text(entry.description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onAppear { durations.load(entry) }
    }
}
