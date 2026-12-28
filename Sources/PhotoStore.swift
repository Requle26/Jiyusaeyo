import Darwin
import Foundation
import ImageIO

struct Photo: Codable, Equatable {
    let id: UUID
    let name: String
}

enum PhotoStoreError: Error {
    case alreadyOpen
}

private final class LibraryLock {
    private let descriptor: Int32

    init(at url: URL) throws {
        let descriptor = open(url.path, O_CREAT | O_CLOEXEC | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let failure = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(descriptor)
            if failure == .EWOULDBLOCK { throw PhotoStoreError.alreadyOpen }
            throw POSIXError(failure)
        }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }
}

final class PhotoStore {
    private let folder: URL
    private let index: URL
    private let libraryLock: LibraryLock
    private(set) var photos: [Photo]

    init() throws {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        folder = support.appendingPathComponent("EdgePhoto", isDirectory: true)
        index = folder.appendingPathComponent("Photos.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        libraryLock = try LibraryLock(at: folder.appendingPathComponent("Library.lock"))
        photos = FileManager.default.fileExists(atPath: index.path)
            ? try JSONDecoder().decode([Photo].self, from: Data(contentsOf: index))
            : []
    }

    func url(for photo: Photo) -> URL {
        folder.appendingPathComponent(photo.id.uuidString)
    }

    func add(_ input: URL) throws {
        guard let source = Self.source(at: input),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let photo = Photo(id: UUID(), name: input.lastPathComponent)
        let destination = url(for: photo)
        try FileManager.default.copyItem(at: input, to: destination)
        do {
            try save(photos + [photo])
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    func remove(_ photo: Photo) throws {
        try save(photos.filter { $0 != photo })
        try? FileManager.default.removeItem(at: url(for: photo))
    }

    private func save(_ updated: [Photo]) throws {
        try JSONEncoder().encode(updated).write(to: index, options: .atomic)
        photos = updated
    }

    private static func source(at url: URL) -> CGImageSource? {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    static func preview(at url: URL, fitting pixelSize: CGSize) -> (image: CGImage, size: CGSize)? {
        guard let source = source(at: url) else { return nil }
        let original = imageSize(in: source)
        let fitted = original.map { fit($0, in: pixelSize) } ?? pixelSize
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(ceil(max(fitted.width, fitted.height)))),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let imageSize = original ?? CGSize(width: image.width, height: image.height)
        return (image, fit(imageSize, in: pixelSize))
    }

    static func imageSize(at url: URL) -> CGSize? {
        guard let source = source(at: url) else { return nil }
        return imageSize(in: source)
    }

    private static func imageSize(in source: CGImageSource) -> CGSize? {
        let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = metadata?[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        let width = metadata?[rotated ? kCGImagePropertyPixelHeight : kCGImagePropertyPixelWidth] as? Double
        let height = metadata?[rotated ? kCGImagePropertyPixelWidth : kCGImagePropertyPixelHeight] as? Double
        guard let width, let height, width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    private static func fit(_ size: CGSize, in limit: CGSize) -> CGSize {
        let scale = min(limit.width / size.width, limit.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
}
