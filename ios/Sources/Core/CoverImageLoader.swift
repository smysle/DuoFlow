import Foundation
import ImageIO
import UIKit

/// Authenticated loopback cover image loader with a 24 MiB bounded memory cache,
/// off-main-thread ImageIO thumbnail downsampling, and waiter-refcounted in-flight cancellation.
@MainActor
public final class CoverImageLoader: CoverImageLoaderProtocol {
    public nonisolated static let memoryCacheLimitBytes = 24 * 1024 * 1024
    public nonisolated static let maxThumbnailPixelSize = 720
    public nonisolated static let maxLightboxPixelSize = 2048
    public nonisolated static let acceptHeaderValue = "image/heic,image/heif,image/webp,image/*;q=0.8"

    private let client: any CoreClientProtocol
    private let session: URLSession
    private let ownsSession: Bool
    private let cache: NSCache<NSString, UIImage>
    private var inFlight: [String: InFlightEntry] = [:]

    private final class InFlightEntry {
        let id: UUID
        let task: Task<UIImage?, Never>
        var waiterIDs: Set<UUID> = []
        var shouldCache = true

        init(id: UUID, task: Task<UIImage?, Never>) {
            self.id = id
            self.task = task
        }
    }

    public init(client: any CoreClientProtocol, session: URLSession? = nil) {
        self.client = client
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            self.session = Self.makeLoopbackImageSession()
            self.ownsSession = true
        }
        let imageCache = NSCache<NSString, UIImage>()
        imageCache.totalCostLimit = Self.memoryCacheLimitBytes
        imageCache.countLimit = 300
        self.cache = imageCache
    }

    deinit {
        if ownsSession {
            session.invalidateAndCancel()
        }
    }

    public func loadImage(rawURL: String, source: CoreMode) async -> UIImage? {
        await loadImage(rawURL: rawURL, source: source, maxPixelSize: nil)
    }

    public func loadImage(rawURL: String, source: CoreMode, maxPixelSize: CGFloat?) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let effectiveMaxPixels = Self.pixelLimit(maxPixelSize)
        let cacheKey = effectiveMaxPixels == Self.maxThumbnailPixelSize
            ? "\(source.id)|\(trimmed)"
            : "\(source.id)|\(effectiveMaxPixels)|\(trimmed)"
        if let cached = cache.object(forKey: cacheKey as NSString) {
            return cached
        }

        let entry: InFlightEntry
        if let existing = inFlight[cacheKey] {
            entry = existing
        } else {
            guard let proxyURL = client.imageProxyURL(for: trimmed, source: source) else {
                return nil
            }

            let currentEndpoint = client.endpoint
            let isCoreHost = CoreClient.isCoreURL(proxyURL, apiBaseURL: currentEndpoint.apiBaseUrl)
            let bearerToken = currentEndpoint.token
            let activeSession = session

            let entryID = UUID()
            let fetchTask = Task<UIImage?, Never> { [weak self] in
                let decoded = await Self.fetchAndDecode(
                    url: proxyURL,
                    session: activeSession,
                    bearerToken: isCoreHost ? bearerToken : nil,
                    maxPixelSize: effectiveMaxPixels
                )
                if let self, let pending = self.inFlight[cacheKey], pending.id == entryID {
                    self.inFlight.removeValue(forKey: cacheKey)
                    if let decoded, pending.shouldCache, !Task.isCancelled {
                        self.cache.setObject(
                            decoded,
                            forKey: cacheKey as NSString,
                            cost: Self.estimatedMemoryCost(of: decoded)
                        )
                    }
                }
                return decoded
            }
            let created = InFlightEntry(id: entryID, task: fetchTask)
            inFlight[cacheKey] = created
            entry = created
        }

        let entryID = entry.id
        let waiterID = UUID()
        entry.waiterIDs.insert(waiterID)

        let decoded = await withTaskCancellationHandler {
            await entry.task.value
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.releaseWaiter(id: waiterID, forKey: cacheKey, entryID: entryID)
            }
        }

        releaseWaiter(id: waiterID, forKey: cacheKey, entryID: entryID)
        return Task.isCancelled ? nil : decoded
    }

    public func trimMemory() {
        cache.removeAllObjects()
        // 告警前的请求仍可交付给可见视图，完成时不再回填缓存。
        for entry in inFlight.values { entry.shouldCache = false }
    }

    private func releaseWaiter(id waiterID: UUID, forKey cacheKey: String, entryID: UUID) {
        guard let entry = inFlight[cacheKey], entry.id == entryID else { return }
        guard entry.waiterIDs.remove(waiterID) != nil else { return }
        if entry.waiterIDs.isEmpty {
            inFlight.removeValue(forKey: cacheKey)
            entry.task.cancel()
        }
    }

    // MARK: - Loopback Session & ImageIO Downsampling

    private static func makeLoopbackImageSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.httpMaximumConnectionsPerHost = 8
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    private nonisolated static func fetchAndDecode(
        url: URL,
        session: URLSession,
        bearerToken: String?,
        maxPixelSize: Int
    ) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(acceptHeaderValue, forHTTPHeaderField: "Accept")
        if let bearerToken, !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled,
                  let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode),
                  !data.isEmpty else {
                return nil
            }
            let decodeTask = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return nil as UIImage? }
                return Self.downsampleImage(from: data, maxPixelSize: maxPixelSize)
            }
            return await withTaskCancellationHandler {
                await decodeTask.value
            } onCancel: {
                decodeTask.cancel()
            }
        } catch {
            return nil
        }
    }

    nonisolated static func pixelLimit(_ requested: CGFloat?) -> Int {
        guard let requested, requested.isFinite, requested > 0 else { return maxThumbnailPixelSize }
        return max(1, Int(min(requested, CGFloat(maxLightboxPixelSize)).rounded()))
    }

    nonisolated static func downsampleImage(from data: Data, maxPixelSize: Int) -> UIImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }

        // 交给 ImageIO 同时处理方向和缩放。缩略失败时避免再全尺寸解码原图。
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: image)
    }

    private nonisolated static func estimatedMemoryCost(of image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return max(1, cgImage.bytesPerRow * cgImage.height)
        }
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        return max(1, width * height * 4)
    }
}
