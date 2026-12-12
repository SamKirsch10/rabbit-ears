// Shared/ImageCache.swift
import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// Two-tier image cache for channel logos and program artwork:
/// - L1: in-memory `NSCache` of pre-decoded `UIImage`s for synchronous first-frame hits while scrolling.
/// - L2: temporary disk cache in `Library/Caches/ImageCache` to avoid re-fetching across launches.
/// Also deduplicates concurrent requests and supplies `TVHClient` credentials to matching server URLs.
@MainActor
final class ImageCache {
    static let shared = ImageCache()

    private static let memoryByteLimit = 64 * 1024 * 1024
    private static let memoryCountLimit = 300
    private static let diskByteLimit = 64 * 1024 * 1024
    private static let maxDiskAge: TimeInterval = 7 * 24 * 60 * 60

    private let memory: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.totalCostLimit = memoryByteLimit
        cache.countLimit = memoryCountLimit
        return cache
    }()

    private var inFlight: [URL: Task<UIImage?, Never>] = [:]
    private let fetcher: ImageFetcher
    private var trimmedThisLaunch = false

    private init() {
        let directory = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("ImageCache", isDirectory: true)
        fetcher = ImageFetcher(directory: directory, maxAge: Self.maxDiskAge)
    }

    /// Synchronous L1 lookup so recycled rows render immediately without flashing a placeholder.
    func memoryImage(for url: URL) -> UIImage? {
        memory.object(forKey: url as NSURL)
    }

    func load(_ url: URL) async -> UIImage? {
        if let cached = memory.object(forKey: url as NSURL) {
            return cached
        }
        if let existing = inFlight[url] {
            return await existing.value
        }

        let credential = serverCredential(for: url)
        let fetcher = self.fetcher
        let task = Task<UIImage?, Never> {
            await fetcher.fetch(url: url, credential: credential)
        }
        inFlight[url] = task

        let image = await task.value
        inFlight[url] = nil

        if let image {
            memory.setObject(image, forKey: url as NSURL, cost: Self.pixelCost(of: image))
            scheduleTrimIfNeeded()
        }
        return image
    }

    private func serverCredential(for url: URL) -> URLCredential? {
        let client = TVHClient.sharedInstance
        guard let base = client.baseURL,
              url.scheme == base.scheme, url.host == base.host, url.port == base.port,
              let username = client.username, !username.isEmpty else {
            return nil
        }
        return URLCredential(user: username, password: client.password ?? "", persistence: .forSession)
    }

    private func scheduleTrimIfNeeded() {
        guard !trimmedThisLaunch else { return }
        trimmedThisLaunch = true
        let fetcher = self.fetcher
        Task.detached(priority: .background) {
            try? await Task.sleep(for: .seconds(5))
            fetcher.trimDiskCache(maxBytes: Self.diskByteLimit)
        }
    }

    private static func pixelCost(of image: UIImage) -> Int {
        if let cg = image.cgImage {
            return cg.bytesPerRow * cg.height
        }
        return max(Int(image.size.width * image.scale * image.size.height * image.scale * 4), 1)
    }
}

/// Drop-in replacement for `AsyncImage` backed by `ImageCache`.
struct CachedAsyncImage<Content: View, Placeholder: View>: View {
    let url: URL?
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var loaded: (url: URL, image: UIImage)?

    var body: some View {
        let current: UIImage? = if let url {
            ImageCache.shared.memoryImage(for: url)
                ?? (loaded?.url == url ? loaded?.image : nil)
        } else {
            nil
        }

        Group {
            if let current {
                content(Image(uiImage: current))
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard let url else {
                loaded = nil
                return
            }
            if let hit = ImageCache.shared.memoryImage(for: url) {
                if loaded?.url != url { loaded = (url, hit) }
                return
            }
            let image = await ImageCache.shared.load(url)
            guard !Task.isCancelled else { return }
            if let image {
                loaded = (url, image)
            }
        }
    }
}

/// Off-main-actor disk cache, authenticated `URLSession` fetch, and off-thread image decode.
private nonisolated final class ImageFetcher: Sendable {
    private let directory: URL?
    private let maxAge: TimeInterval
    private let session: URLSession

    init(directory: URL?, maxAge: TimeInterval) {
        self.directory = directory
        self.maxAge = maxAge
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    func fetch(url: URL, credential: URLCredential?) async -> UIImage? {
        let fileURL = cacheFileURL(for: url)
        if let fileURL, let diskData = readFreshDiskData(at: fileURL) {
            if let decoded = await decode(diskData) {
                return decoded
            }
            try? FileManager.default.removeItem(at: fileURL)
        }

        let authDelegate = credential.map(AuthDelegate.init)
        guard let (data, response) = try? await session.data(for: URLRequest(url: url), delegate: authDelegate),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let decoded = await decode(data) else {
            return nil
        }

        if let fileURL {
            writeDiskData(data, to: fileURL)
        }
        return decoded
    }

    func trimDiskCache(maxBytes: Int) {
        guard let directory else { return }
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: .skipsHiddenFiles
        ) else { return }

        let cutoff = Date().addingTimeInterval(-maxAge)
        var kept: [(url: URL, date: Date, size: Int)] = []
        var totalSize = 0

        for file in files {
            guard let values = try? file.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let date = values.contentModificationDate ?? .distantPast
            if date < cutoff {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            let size = values.fileSize ?? 0
            totalSize += size
            kept.append((file, date, size))
        }

        guard totalSize > maxBytes else { return }
        for item in kept.sorted(by: { $0.date < $1.date }) {
            try? FileManager.default.removeItem(at: item.url)
            totalSize -= item.size
            if totalSize <= maxBytes { break }
        }
    }

    private func decode(_ data: Data) async -> UIImage? {
        guard let raw = UIImage(data: data) else { return nil }
        return await raw.byPreparingForDisplay() ?? raw
    }

    private func cacheFileURL(for url: URL) -> URL? {
        guard let directory else { return nil }
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    private func readFreshDiskData(at fileURL: URL) -> Data? {
        guard let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]),
              let modified = values.contentModificationDate,
              Date().timeIntervalSince(modified) < maxAge else {
            return nil
        }
        return try? Data(contentsOf: fileURL)
    }

    private func writeDiskData(_ data: Data, to fileURL: URL) {
        guard let directory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}

private nonisolated final class AuthDelegate: NSObject, URLSessionTaskDelegate {
    private let credential: URLCredential

    init(credential: URLCredential) {
        self.credential = credential
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest,
              challenge.previousFailureCount == 0 else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, credential)
    }
}
