import Foundation

/// Lightweight, strictly memory-bounded staging cache for macOS Safe Save (`.sb-*`) temp folders
/// and atomic rename swaps. Prevents `.sb-*` clutter in FynnCloud Drive/Trash and turns Safe Save
/// temp-file swaps into clean in-place file updates that preserve file UUIDs and version history.
actor SafeSaveStaging {
    static let shared = SafeSaveStaging()

    static let maxFileBytes = 16 * 1024 * 1024   // 16 MiB max per staged Safe Save file
    static let maxTotalBytes = 32 * 1024 * 1024  // 32 MiB hard total cap across container
    static let ttl: TimeInterval = 120           // 2 min safety TTL for abandoned saves

    struct StagedFile: Sendable {
        var data: Data
        var contentType: String
        var modified: Date
        var expiresAt: Date
    }

    struct StagedDir: Sendable {
        var modified: Date
        var expiresAt: Date
    }

    struct ParkedFile: Sendable {
        let originalSegments: [String]
        let file: FileIndexItemDTO
        var expiresAt: Date
    }

    struct ChildSummary: Sendable {
        let name: String
        let isDirectory: Bool
        let size: Int64
        let contentType: String
        let modified: Date
    }

    private var dirs: [String: StagedDir] = [:]
    private var files: [String: StagedFile] = [:]
    private var parked: [String: ParkedFile] = [:]
    /// Maps normalized original path key -> normalized parked `.sb-*` key while macOS swaps files.
    private var hiddenOriginals: [String: String] = [:]
    /// Tracks `.sb-*` subtrees that exceeded `maxFileBytes` and fell back to server storage.
    private var serverFallbacks: [String: Date] = [:]
    private var totalBytes: Int = 0

    static func isSafeSaveSegment(_ name: String) -> Bool {
        name.contains(".sb-")
    }

    static func isSafeSavePath(_ segments: [String]) -> Bool {
        segments.contains(where: isSafeSaveSegment)
    }

    private func makeKey(user: String, segments: [String]) -> String {
        "\(user)::/" + segments.joined(separator: "/")
    }

    private func prefixForUser(_ user: String, parentSegments: [String]) -> String {
        if parentSegments.isEmpty {
            return "\(user)::/"
        }
        return "\(user)::/" + parentSegments.joined(separator: "/") + "/"
    }

    private func sweep(now: Date = Date()) {
        for (key, dir) in dirs where dir.expiresAt <= now {
            dirs.removeValue(forKey: key)
        }
        for (key, file) in files where file.expiresAt <= now {
            totalBytes = max(0, totalBytes - file.data.count)
            files.removeValue(forKey: key)
        }
        for (key, entry) in parked where entry.expiresAt <= now {
            parked.removeValue(forKey: key)
            hiddenOriginals = hiddenOriginals.filter { $0.value != key }
        }
        for (key, expiresAt) in serverFallbacks where expiresAt <= now {
            serverFallbacks.removeValue(forKey: key)
        }
    }

    func markServerFallback(user: String, segments: [String]) {
        let now = Date()
        sweep(now: now)
        serverFallbacks[makeKey(user: user, segments: segments)] = now.addingTimeInterval(Self.ttl * 5)
    }

    func isServerFallback(user: String, segments: [String]) -> Bool {
        sweep()
        let key = makeKey(user: user, segments: segments)
        if serverFallbacks[key] != nil { return true }
        return serverFallbacks.keys.contains { key.hasPrefix($0 + "/") }
    }

    func createDir(user: String, segments: [String]) {
        let now = Date()
        sweep(now: now)
        let key = makeKey(user: user, segments: segments)
        dirs[key] = StagedDir(modified: now, expiresAt: now.addingTimeInterval(Self.ttl))
    }

    func hasDir(user: String, segments: [String]) -> StagedDir? {
        sweep()
        return dirs[makeKey(user: user, segments: segments)]
    }

    /// Stores a staged file. Returns `true` if newly created, `false` if updated,
    /// or `nil` if the payload would exceed the memory cap (caller should fall back to server).
    func putFile(user: String, segments: [String], data: Data, contentType: String) -> Bool? {
        let now = Date()
        sweep(now: now)
        guard data.count <= Self.maxFileBytes else { return nil }

        let key = makeKey(user: user, segments: segments)
        let existingSize = files[key]?.data.count ?? 0
        let delta = data.count - existingSize
        guard totalBytes + delta <= Self.maxTotalBytes else { return nil }

        let created = files[key] == nil
        files[key] = StagedFile(
            data: data,
            contentType: contentType,
            modified: now,
            expiresAt: now.addingTimeInterval(Self.ttl)
        )
        totalBytes += delta
        return created
    }

    func getFile(user: String, segments: [String]) -> StagedFile? {
        sweep()
        return files[makeKey(user: user, segments: segments)]
    }

    func takeFile(user: String, segments: [String]) -> StagedFile? {
        sweep()
        let key = makeKey(user: user, segments: segments)
        guard let removed = files.removeValue(forKey: key) else { return nil }
        totalBytes = max(0, totalBytes - removed.data.count)
        return removed
    }

    func parkOriginal(
        user: String,
        originalSegments: [String],
        parkedSegments: [String],
        file: FileIndexItemDTO
    ) {
        let now = Date()
        sweep(now: now)
        let origKey = makeKey(user: user, segments: originalSegments)
        let parkedKey = makeKey(user: user, segments: parkedSegments)
        parked[parkedKey] = ParkedFile(
            originalSegments: originalSegments,
            file: file,
            expiresAt: now.addingTimeInterval(Self.ttl)
        )
        hiddenOriginals[origKey] = parkedKey
    }

    func getParked(user: String, segments: [String]) -> ParkedFile? {
        sweep()
        return parked[makeKey(user: user, segments: segments)]
    }

    func takeParked(user: String, segments: [String]) -> ParkedFile? {
        sweep()
        let key = makeKey(user: user, segments: segments)
        guard let removed = parked.removeValue(forKey: key) else { return nil }
        hiddenOriginals = hiddenOriginals.filter { $0.value != key }
        return removed
    }

    func isHiddenOriginal(user: String, segments: [String]) -> Bool {
        sweep()
        return hiddenOriginals[makeKey(user: user, segments: segments)] != nil
    }

    /// Unhides `segments` when a replacement file moves into place, returning the parked original
    /// metadata so the caller can overwrite that exact file ID in-place (preserving version history).
    func consumeHiddenOriginal(user: String, segments: [String]) -> FileIndexItemDTO? {
        sweep()
        let origKey = makeKey(user: user, segments: segments)
        guard let parkedKey = hiddenOriginals.removeValue(forKey: origKey) else { return nil }
        return parked[parkedKey]?.file
    }

    func listDirectChildren(user: String, parentSegments: [String]) -> [ChildSummary] {
        sweep()
        let prefix = prefixForUser(user, parentSegments: parentSegments)
        var results: [ChildSummary] = []

        for (key, dir) in dirs where key.hasPrefix(prefix) {
            let rest = String(key.dropFirst(prefix.count))
            if !rest.isEmpty && !rest.contains("/") {
                results.append(ChildSummary(
                    name: rest,
                    isDirectory: true,
                    size: 0,
                    contentType: "httpd/unix-directory",
                    modified: dir.modified
                ))
            }
        }
        for (key, file) in files where key.hasPrefix(prefix) {
            let rest = String(key.dropFirst(prefix.count))
            if !rest.isEmpty && !rest.contains("/") {
                results.append(ChildSummary(
                    name: rest,
                    isDirectory: false,
                    size: Int64(file.data.count),
                    contentType: file.contentType,
                    modified: file.modified
                ))
            }
        }
        for (key, entry) in parked where key.hasPrefix(prefix) {
            let rest = String(key.dropFirst(prefix.count))
            if !rest.isEmpty && !rest.contains("/") {
                results.append(ChildSummary(
                    name: rest,
                    isDirectory: entry.file.isDirectory,
                    size: entry.file.size,
                    contentType: entry.file.contentType,
                    modified: entry.file.lastModified ?? entry.file.createdAt ?? Date()
                ))
            }
        }
        return results
    }

    /// Deletes a staged file, parked alias, or staged directory (recursively).
    /// Returns `true` if any staged state was matched and removed.
    func deletePath(user: String, segments: [String]) -> Bool {
        sweep()
        let key = makeKey(user: user, segments: segments)
        let dirPrefix = key + "/"
        var removedAny = false

        if let removedFile = files.removeValue(forKey: key) {
            totalBytes = max(0, totalBytes - removedFile.data.count)
            removedAny = true
        }
        if parked.removeValue(forKey: key) != nil {
            hiddenOriginals = hiddenOriginals.filter { $0.value != key }
            removedAny = true
        }
        if dirs.removeValue(forKey: key) != nil {
            removedAny = true
        }

        for childKey in Array(files.keys) where childKey.hasPrefix(dirPrefix) {
            if let removed = files.removeValue(forKey: childKey) {
                totalBytes = max(0, totalBytes - removed.data.count)
                removedAny = true
            }
        }
        for childKey in Array(dirs.keys) where childKey.hasPrefix(dirPrefix) {
            dirs.removeValue(forKey: childKey)
            removedAny = true
        }
        for childKey in Array(parked.keys) where childKey.hasPrefix(dirPrefix) {
            parked.removeValue(forKey: childKey)
            hiddenOriginals = hiddenOriginals.filter { $0.value != childKey }
            removedAny = true
        }

        return removedAny
    }
}
