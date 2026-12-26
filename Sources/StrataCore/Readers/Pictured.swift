import Foundation

/// Formats of which Strata only knows where their picture is.
enum Pictured {
    private static let types: Set<String> = ["png", "jpg", "jpeg", "tiff", "tif", "gif", "bmp", "webp", "heic", "pdf"]

    static func read(_ source: Source) throws -> Reading {
        var info = stat()
        guard stat(source.file.path, &info) == 0 else { throw ReadError.damaged("it is missing") }
        if info.st_mode & S_IFMT == S_IFDIR { return Reading(preview: package(source)) }
        let bytes = try source.bytes()
        guard bytes.count > 0 else { throw ReadError.truncated }
        return Reading(preview: ZipFile.isZip(bytes) ? member(of: try ZipFile(bytes)) : find(in: bytes))
    }

    /// Thumbnails and previews have telling names. The largest is the best.
    static func member(of zip: ZipFile) -> Data? {
        let found = zip.entries.filter { entry in
            let name = entry.name.lowercased()
            return types.contains((name as NSString).pathExtension) && entry.size < 64 << 20 && ["thumbnail", "preview", "quicklook", "mergedimage"].contains { name.contains($0) }
        }
        return found.sorted { $0.size > $1.size }.lazy.compactMap { try? zip.read($0) }.first { !$0.isEmpty }
    }

    static func package(_ source: Source) -> Data? {
        let folders = ["QuickLook", "Quicklook", "", "Contents", "Metadata"], names = ["preview", "thumbnail"]
        for folder in folders {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: source.file.appending(path: folder).path)) ?? []
            let found = files.filter { file in types.contains((file as NSString).pathExtension.lowercased()) && names.contains { file.lowercased().hasPrefix($0) } }.sorted()
            if let file = found.first, let data = try? source.bytes(folder.isEmpty ? file : "\(folder)/\(file)").data { return data }
        }
        return nil
    }

    /// The first PNG or JPEG picture written into a file as it is.
    static func find(in bytes: Bytes, from place: Int = 0, limit: Int = 16 << 20) -> Data? {
        if let start = sign([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], bytes, place, limit), let end = bytes.find("IEND", from: start, limit: 64 << 20) { return try? bytes.slice(start, end + 8 - start).data }
        guard let start = [0xe0, 0xe1, 0xdb, 0xee].compactMap({ sign([0xff, 0xd8, 0xff, $0], bytes, place, limit) }).min() else { return nil }
        // Programs that read JPEG stop at its end by themselves.
        return try? bytes.slice(start, min(bytes.count - start, 16 << 20)).data
    }

    private static func sign(_ pattern: [UInt8], _ bytes: Bytes, _ place: Int, _ limit: Int) -> Int? {
        guard place >= 0, place < bytes.count, let base = bytes.buffer.baseAddress else { return nil }
        return memmem(base + place, min(limit, bytes.count - place), pattern, pattern.count).map { UnsafeRawPointer($0) - base }
    }
}

/// Affinity files before and after version 3. Only their picture is safe to
/// read: the document inside is private and different in every version.
enum Affinity {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.count >= 64 else { throw ReadError.truncated }
        guard bytes.starts(with: [0x00, 0xff, 0x4b, 0x41]) else { throw ReadError.damaged("not an Affinity file") }
        let table = try bytes.le64(16), picture = try bytes.le64(24)
        guard table < bytes.count, picture < bytes.count else { throw ReadError.truncated }
        return Reading(preview: Pictured.find(in: bytes, from: picture, limit: 4096) ?? Pictured.find(in: bytes))
    }
}
