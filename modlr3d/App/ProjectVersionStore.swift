//
//  ProjectVersionStore.swift
//  modlr3d
//
//  Project Versions (spec §13.3): earlier states of a design, kept on the
//  device. Each design (by `Project.versionsKey`) has a folder of numbered
//  snapshots — the design as an .mdlr archive without its thumbnail, the
//  thumbnail beside it, and an index — written by the editor as you work
//  (`EditorView`) and listed, restored or opened as a copy from the gallery
//  (`ProjectVersionsView`). Files rather than SwiftData rows: a snapshot is a
//  whole design, and keeping it out of the store keeps the store small and
//  its schema unchanged.
//

import Foundation

struct ProjectVersionStore {
    /// One snapshot, as the index lists it.
    struct Version: Codable, Equatable, Identifiable {
        var number: Int
        var created: Date
        /// Why it was taken when not simply as you worked:
        /// "Before restoring version 3", "Restored from version 3".
        var note: String?
        /// The name you gave it ("Before the fillets"): a named version is
        /// a milestone, never dropped to make room.
        var name: String?
        var bodies: Int
        var bytes: Int
        var id: Int { number }
    }

    /// Versions kept per design besides the named ones; the oldest go first.
    static let limit = 50
    /// While editing, at most one version per this many seconds.
    static let interval: TimeInterval = 600

    let root: URL

    static let shared = ProjectVersionStore(root: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ProjectVersions", isDirectory: true))

    private static let lock = NSLock()

    private func folder(_ key: UUID) -> URL {
        root.appendingPathComponent(key.uuidString, isDirectory: true)
    }
    private func indexURL(_ key: UUID) -> URL { folder(key).appendingPathComponent("index.json") }
    private func archiveURL(_ key: UUID, _ number: Int) -> URL { folder(key).appendingPathComponent("\(number).mdlr") }
    private func thumbnailURL(_ key: UUID, _ number: Int) -> URL { folder(key).appendingPathComponent("\(number).png") }

    /// The design's versions, newest first.
    func versions(_ key: UUID) -> [Version] {
        Self.lock.withLock {
            unlockedVersions(key)
        }
    }

    private func unlockedVersions(_ key: UUID) -> [Version] {
        if let data = try? Data(contentsOf: indexURL(key)),
           let list = try? JSONDecoder().decode([Version].self, from: data) {
            return list.sorted { $0.number > $1.number }
        }
        return rebuildIndex(key)
    }

    /// Rebuilds the version index by scanning snapshot files on disk when
    /// `index.json` is missing or fails to decode. Only writes `index.json`
    /// when none exists on disk, so an unreadable index is never overwritten.
    private func rebuildIndex(_ key: UUID) -> [Version] {
        let dir = folder(key)
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var rebuilt: [Version] = []
        for url in urls where url.pathExtension.lowercased() == "mdlr" {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey])
            guard values?.isRegularFile != false,
                  let number = Int(url.deletingPathExtension().lastPathComponent),
                  number > 0,
                  let bytes = values?.fileSize,
                  bytes > 0 else { continue }
            let created = values?.creationDate ?? values?.contentModificationDate ?? Date()
            rebuilt.append(Version(
                number: number,
                created: created,
                note: nil,
                name: nil,
                bodies: 0,
                bytes: bytes
            ))
        }
        rebuilt.sort { $0.number > $1.number }
        let index = indexURL(key)
        if !fm.fileExists(atPath: index.path),
           !rebuilt.isEmpty,
           let encoded = try? JSONEncoder().encode(rebuilt) {
            try? encoded.write(to: index, options: .atomic)
        }
        return rebuilt
    }

    /// A version as an archive, its thumbnail back in place.
    func archive(_ key: UUID, number: Int) -> ProjectArchive? {
        guard let data = try? Data(contentsOf: archiveURL(key, number)),
              var archive = ProjectArchive.decode(data) else { return nil }
        archive.thumbnail = thumbnail(key, number: number)
        return archive
    }

    func thumbnail(_ key: UUID, number: Int) -> Data? {
        try? Data(contentsOf: thumbnailURL(key, number))
    }

    /// Keep `archive` as the design's next version — unless it is the same
    /// as the latest one, byte for byte (its thumbnail aside). Returns the
    /// version written.
    @discardableResult
    func record(_ archive: ProjectArchive, key: UUID, note: String? = nil, name: String? = nil,
                now: Date = Date()) -> Version? {
        let name = Self.cleaned(name)
        var bare = archive
        let thumbnail = bare.thumbnail
        bare.thumbnail = nil
        guard let data = bare.encoded() else { return nil }
        return Self.lock.withLock {
            var list = unlockedVersions(key)
            if note == nil, let latest = list.first,
               (try? Data(contentsOf: archiveURL(key, latest.number))) == data {
                // Saving a name for the design as it already is names the latest.
                guard let name else { return nil }
                return unlockedRename(key, number: latest.number, to: name)
            }
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: folder(key), withIntermediateDirectories: true)
                let version = Version(number: (list.first?.number ?? 0) + 1, created: now, note: note, name: name,
                                      bodies: archive.bodies.count, bytes: data.count)
                try data.write(to: archiveURL(key, version.number), options: .atomic)
                if let thumbnail { try? thumbnail.write(to: thumbnailURL(key, version.number), options: .atomic) }
                list.insert(version, at: 0)
                let dropped = Self.overLimit(list)
                for old in dropped {
                    try? fm.removeItem(at: archiveURL(key, old.number))
                    try? fm.removeItem(at: thumbnailURL(key, old.number))
                }
                list.removeAll { dropped.contains($0) }
                try writeIndex(list, key: key)
                return version
            } catch {
                return nil
            }
        }
    }

    /// The unnamed versions past the newest `limit` of them (newest-first list).
    static func overLimit(_ list: [Version]) -> [Version] {
        Array(list.filter { $0.name == nil }.dropFirst(limit))
    }

    /// Name a version, or (nil / blank) take its name off. Returns it renamed.
    @discardableResult
    func rename(_ key: UUID, number: Int, to name: String?) -> Version? {
        Self.lock.withLock {
            unlockedRename(key, number: number, to: name)
        }
    }

    private func unlockedRename(_ key: UUID, number: Int, to name: String?) -> Version? {
        var list = unlockedVersions(key)
        guard let i = list.firstIndex(where: { $0.number == number }) else { return nil }
        list[i].name = Self.cleaned(name)
        guard (try? writeIndex(list, key: key)) != nil else { return nil }
        return list[i]
    }

    /// Writes `index.json` atomically. If an existing `index.json` fails to
    /// decode, copy it aside under a unique `index.json.corrupt-*` name first
    /// so user-assigned version names and notes are never silently lost.
    private func writeIndex(_ list: [Version], key: UUID) throws {
        let index = indexURL(key)
        let fm = FileManager.default
        if let existing = try? Data(contentsOf: index),
           (try? JSONDecoder().decode([Version].self, from: existing)) == nil {
            let backup = folder(key).appendingPathComponent("index.json.corrupt-\(UUID().uuidString)")
            try? fm.copyItem(at: index, to: backup)
        }
        try JSONEncoder().encode(list).write(to: index, options: .atomic)
    }

    /// A name trimmed, at most 80 characters; nil when nothing is left.
    static func cleaned(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return String(name.prefix(80))
    }

    /// Forget every version of a deleted design.
    func removeAll(_ key: UUID?) {
        guard let key else { return }
        Self.lock.withLock {
            try? FileManager.default.removeItem(at: folder(key))
        }
    }
}
