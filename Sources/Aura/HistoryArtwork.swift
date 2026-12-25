import Foundation
import ImageIO
import SwiftData
import UniformTypeIdentifiers

/// Covers kept beside listening history. Rows draw at thumbnail size, so storing
/// the full download per play costs hundreds of megabytes for no visible gain.
enum HistoryArtwork {
    static let maximumPixelSize = 160
    /// Anything at or below this is already thumbnail-sized and kept verbatim.
    static let passthroughLimit = 24_000

    /// Returns bytes suitable for a history row, or `nil` when the data is not an image.
    static func thumbnail(from data: Data) -> Data? {
        guard data.count > passthroughLimit else { return data }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

extension PersistenceStore {
    /// Shrinks covers written by earlier versions, newest plays first. Only the
    /// artwork column changes; titles, dates, and outcomes are never touched.
    /// Works in small main-context batches so it cannot conflict with recording.
    /// Returns false when it was cancelled or could not save.
    @discardableResult
    func compactStoredArtwork(batchSize: Int = 25, pause: Duration = .seconds(1)) async -> Bool {
        var offset = 0
        while !Task.isCancelled {
            var descriptor = FetchDescriptor<ActivityRecord>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
            descriptor.fetchLimit = batchSize
            descriptor.fetchOffset = offset
            guard let rows = try? context.fetch(descriptor) else { return false }
            if rows.isEmpty { return true }
            let beyondLimit = offset >= IntegrationPolicy.historyArtworkRecordLimit
            var oversized: [(id: UUID, data: Data)] = []
            var changed = false
            for row in rows {
                guard let data = row.artworkData else { continue }
                if beyondLimit {
                    row.artworkData = nil
                    changed = true
                } else if data.count > HistoryArtwork.passthroughLimit {
                    oversized.append((row.id, data))
                }
            }
            if !oversized.isEmpty {
                let work = oversized
                let thumbnails = await Task.detached(priority: .utility) {
                    work.map { item in autoreleasepool { (item.id, HistoryArtwork.thumbnail(from: item.data)) } }
                }.value
                for (id, thumbnail) in thumbnails {
                    // Refetch: the row may have been deleted while decoding.
                    guard let thumbnail,
                        let row = try? context.fetch(FetchDescriptor<ActivityRecord>(predicate: #Predicate { $0.id == id })).first
                    else { continue }
                    row.artworkData = thumbnail
                    changed = true
                }
            }
            if changed {
                save()
                if lastError != nil { return false }
                try? await Task.sleep(for: pause)
            } else {
                await Task.yield()
            }
            offset += rows.count
        }
        return false
    }
}
