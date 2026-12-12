import Foundation

/// A moment inside one clip, from Steam's timeline for the session it was
/// recorded in: an event a game reported, or one Steam added itself.
struct ClipMarker: Hashable {
    /// Seconds from the start of the clip.
    let time: Double
    let title: String
}

/// Reads the timeline data Steam writes next to its recordings:
///
///     <gamerecordings>/gamerecording.pb        index: timeline -> recordings
///     <gamerecordings>/timelines/<id>.json      one file per game session
///     <gamerecordings>/video/bg_<appid>_...      the recordings themselves
///
/// A timeline spans a whole session and usually covers several recordings, so
/// the index's per-recording offset is what places an event inside a clip.
/// Timeline times are milliseconds from the session start. Folder names only
/// carry whole seconds, so they are never used for alignment.
enum SteamTimeline {

    /// Markers for `clip`, or none if Steam left no timeline for it.
    /// `achievements` maps API names to display names; by default it comes
    /// from the schema Steam cached for the clip's game.
    static func markers(for clip: Clip, achievements: [String: String]? = nil) -> [ClipMarker] {
        let root = clip.url.deletingLastPathComponent().deletingLastPathComponent()
        guard let placement = index(at: root)[clip.id] ?? history(at: root)[clip.id],
              let timeline = Self.timeline(at: root.appending(path: "timelines/\(placement.timelineID).json"))
        else { return [] }
        let names = achievements ?? AchievementSchema.names(appID: clip.appID)

        return timeline.entries.compactMap { entry -> ClipMarker? in
            let start = (entry.time - timeline.start - placement.offset) / 1000
            let end = start + (entry.duration ?? 0) / 1000
            // A range that began before the clip still marks where the clip opens.
            guard start < clip.duration, end >= 0 else { return nil }
            let title = entry.achievement.flatMap { names[$0] }.map(Timeline.achievementTitle) ?? entry.title
            return ClipMarker(time: max(start, 0), title: title)
        }
        .sorted { $0.time < $1.time }
    }

    // MARK: - gamerecording.pb

    struct Placement: Equatable {
        let timelineID: String
        /// Milliseconds from the timeline start to the first frame of the recording.
        let offset: Double
    }

    /// Recording folder name -> where it sits in its timeline. Cached per root:
    /// every clip in a library shares one index.
    static func index(at root: URL) -> [String: Placement] {
        index(file: root.appending(path: "gamerecording.pb"))
    }

    /// Field numbers, read from real files (Valve publishes no schema):
    ///   1  timeline (repeated) { 1 id, 2 app ID, 3 start (unix s), 4 length (ms),
    ///                            5 recording (repeated) { 1 folder, 2 offset (ms), 3 length (ms) } }
    static func parseIndex(_ data: Data) -> [String: Placement] {
        var result: [String: Placement] = [:]
        for timeline in ProtoReader(data).messages(field: 1) {
            guard let id = timeline.string(field: 1) else { continue }
            for recording in timeline.messages(field: 5) {
                guard let folder = recording.string(field: 1) else { continue }
                result[folder] = Placement(timelineID: id, offset: Double(recording.varint(field: 2) ?? 0))
            }
        }
        return result
    }

    private static let cache = FileCache<[String: Placement]>()

    // MARK: - .index-history

    /// Recordings that Steam's current index no longer lists, from older
    /// versions of it. Steam drops a recording from the index when its buffer
    /// deletes the video, and a rebuilt machine starts a fresh index. An
    /// archive that only adds files keeps those videos and their timelines,
    /// but not the index entries that place them, so an uploader may save
    /// each version of the index beside the library:
    ///
    ///     <parent>/<library>/gamerecording.pb
    ///     <parent>/.index-history/<library>/gamerecording-<yyyyMMdd-HHmmss>-<hash>.pb
    ///
    /// The folder sits outside the library so that nothing scanning the
    /// library can take an old index for the current one. The time is UTC, so
    /// names sort oldest to newest, and the newest version that lists a
    /// recording wins. Two versions saved in the same second sort by their
    /// hash instead, which is harmless: Steam fixes a recording's timeline
    /// and offset when it records it, and later versions only add or drop
    /// recordings, so every version that lists one places it the same way.
    /// Empty when there is no such folder, as on a Mac's own Steam library.
    static func history(at root: URL) -> [String: Placement] {
        let folder = root.deletingLastPathComponent()
            .appending(path: ".index-history", directoryHint: .isDirectory)
            .appending(path: root.lastPathComponent, directoryHint: .isDirectory)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? [])
            .filter(isHistoryName)
            .sorted()
        guard !names.isEmpty else { return [:] }
        return historyCache.value(for: folder, files: names.map { folder.appending(path: $0) }) { files in
            var merged: [String: Placement] = [:]
            var complete = true
            for file in files {
                guard let data = try? Data(contentsOf: file) else { complete = false; continue }
                merged.merge(parseIndex(data)) { _, newer in newer }
            }
            return (merged, complete)
        }
    }

    /// `gamerecording-20261211-220512-3fa9c0d1e2b4.pb`, and nothing else in
    /// the folder: a stray file must not sort in among the versions.
    static func isHistoryName(_ name: String) -> Bool {
        name.wholeMatch(of: #/gamerecording-\d{8}-\d{6}-[0-9A-Fa-f]+\.pb/#) != nil
    }

    private static func index(file url: URL) -> [String: Placement] {
        cache.value(for: url) {
            guard let data = try? Data(contentsOf: url) else { return [:] }
            return parseIndex(data)
        }
    }

    private static let historyCache = FolderCache<[String: Placement]>()

    // MARK: - timelines/<id>.json

    /// A session's recordings share one timeline, so parse it once per change.
    static func timeline(at url: URL) -> Timeline? {
        timelineCache.value(for: url) { Timeline(contentsOf: url) }
    }

    private static let timelineCache = FileCache<Timeline?>()

    struct Timeline {
        struct Entry {
            let time: Double          // ms from the timeline start
            let duration: Double?     // ms, for events that span time
            let title: String
            /// API name of an unlocked achievement ("HL2_GET_CROWBAR"), which
            /// `title` falls back to when no display name is known.
            var achievement: String? = nil
        }

        static func achievementTitle(_ name: String) -> String { "Achievement: \(name)" }

        let start: Double
        let entries: [Entry]

        init?(contentsOf url: URL) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            self.init(data: data)
        }

        /// A game state held for less than this ("Loading...") is not a chapter.
        static let minimumStateLength: Double = 5_000

        /// Steam writes numbers as strings ("429813"). Entry types, as seen in
        /// Left 4 Dead 2 and Half-Life 2 timelines:
        ///
        ///   event              a game's marker: title, optional description
        ///   screenshot         a screenshot taken in the session
        ///   state_description  what the game is doing ("Dead Center - 1: Hotel",
        ///                      "Loading..."), in effect until the next one
        ///   gamemode, phase    playing/menus flags and chapter ranges; the
        ///                      games also add an event for each chapter
        ///   error              Steam's own failures ("#GameRecording_RecordingFailed")
        ///
        /// and, from a Half-Life 2: VR Mod session:
        ///
        ///   achievement        an unlock, named only by its API name
        ///                      ("achievement_name": "HL2_GET_CROWBAR")
        init?(data: Data) {
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            start = Self.number(json["starttime"]) ?? 0
            let end = Self.number(json["endtime"]) ?? .infinity
            let raw = (json["entries"] as? [[String: Any]] ?? [])
                .compactMap { entry in Self.number(entry["time"]).map { (time: $0, entry: entry) } }
                .sorted { $0.time < $1.time }

            var entries: [Entry] = []
            var lastState: String?
            for (i, (time, entry)) in raw.enumerated() {
                switch entry["type"] as? String ?? "" {
                case "error", "gamemode", "phase":
                    continue
                case "screenshot":
                    entries.append(Entry(time: time, duration: nil, title: "Screenshot"))
                case "achievement":
                    guard let name = Self.text(entry["achievement_name"]) else { continue }
                    entries.append(Entry(time: time, duration: nil, title: Self.achievementTitle(name),
                                         achievement: name))
                case "state_description":
                    guard let state = Self.text(entry["title"]), state != lastState else { continue }
                    let next = raw[(i + 1)...].first { $0.entry["type"] as? String == "state_description" }?.time ?? end
                    guard next - time >= Self.minimumStateLength else { continue }
                    lastState = state
                    // Half-Life 2 names each chapter in an event a second
                    // before the state: "New Chapter: POINT INSERTION".
                    if let previous = entries.last, time - previous.time < Self.minimumStateLength,
                       previous.title.localizedCaseInsensitiveContains(state) { continue }
                    entries.append(Entry(time: time, duration: nil, title: state))
                default:
                    // "Achievement Progress: Lambda Locator (1/45)"
                    let parts = [entry["title"], entry["description"]].compactMap(Self.text)
                    guard !parts.isEmpty else { continue }
                    entries.append(Entry(time: time, duration: Self.number(entry["duration"]),
                                         title: parts.joined(separator: ": ")))
                }
            }
            self.entries = entries
        }

        private static func number(_ value: Any?) -> Double? {
            switch value {
            case let n as NSNumber: return n.doubleValue
            case let s as String: return Double(s)
            default: return nil
            }
        }

        /// Readable single-line text, or nil if there is none. Games pad their
        /// strings ("Rise and shine. "), and chapter titles are one line.
        private static func text(_ value: Any?) -> String? {
            guard let string = value as? String else { return nil }
            let words = string.split(whereSeparator: \.isWhitespace)
            return words.isEmpty ? nil : SteamTimeline.readable(words.joined(separator: " "))
        }
    }

    /// Steam stores its own strings as localization tokens. Turn
    /// "#GameRecording_UserMarker" into "User marker"; leave real text alone.
    static func readable(_ text: String) -> String {
        guard text.hasPrefix("#") else { return text }
        let token = text.dropFirst().split(separator: "_").last.map(String.init) ?? String(text.dropFirst())
        var words: [String] = []
        for character in token {
            if character.isUppercase || words.isEmpty { words.append(String(character)) }
            else { words[words.count - 1].append(character) }
        }
        let sentence = words.joined(separator: " ").lowercased()
        return sentence.prefix(1).uppercased() + sentence.dropFirst()
    }
}

/// Just enough protobuf to walk Steam's index: varints, and length-delimited
/// fields read as strings or nested messages. Unknown fields are skipped.
struct ProtoReader {
    private var fields: [(number: Int, varint: UInt64?, bytes: Data?)] = []

    init(_ data: Data) {
        let bytes = [UInt8](data)
        var i = 0
        func varint() -> UInt64? {
            var result: UInt64 = 0, shift: UInt64 = 0
            while i < bytes.count, shift < 64 {
                let byte = bytes[i]; i += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
            }
            return nil
        }
        while i < bytes.count, let key = varint() {
            let number = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let value = varint() else { return }
                fields.append((number, value, nil))
            case 1:
                guard bytes.count - i >= 8 else { return }
                i += 8
            case 2:
                guard let length = varint(), length <= UInt64(bytes.count - i) else { return }
                fields.append((number, nil, Data(bytes[i..<i + Int(length)])))
                i += Int(length)
            case 5:
                guard bytes.count - i >= 4 else { return }
                i += 4
            default: return   // groups and anything else: stop rather than misread
            }
        }
    }

    func varint(field: Int) -> UInt64? { fields.first { $0.number == field }?.varint }

    func string(field: Int) -> String? {
        fields.first { $0.number == field }?.bytes.flatMap { String(data: $0, encoding: .utf8) }
    }

    func messages(field: Int) -> [ProtoReader] {
        fields.filter { $0.number == field }.compactMap { $0.bytes.map(ProtoReader.init) }
    }
}

/// Parses a file once per modification date, so a rescan picks up changes
/// without re-reading an unchanged index for every clip.
final class FileCache<Value>: @unchecked Sendable {
    private var entries: [URL: (modified: Date?, value: Value)] = [:]
    private let lock = NSLock()

    func value(for url: URL, load: () -> Value) -> Value {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        lock.lock(); defer { lock.unlock() }
        if let hit = entries[url], hit.modified == modified { return hit.value }
        let value = load()
        entries[url] = (modified, value)
        return value
    }
}

/// Builds a value from several files once per state of all of them: their
/// names, modification dates and sizes. That covers a file added, removed or
/// rewritten in place. The folder's own modification date would not:
/// not every file system updates it (cloud-synced folders among them), and
/// it does not change when a file inside is rewritten.
///
/// `load` reports whether it read every file. A result built with a file
/// missing is returned but not kept, so the next call tries again rather
/// than serving a gap until something else changes.
final class FolderCache<Value>: @unchecked Sendable {
    private var entries: [URL: (signature: [String], value: Value)] = [:]
    private let lock = NSLock()

    func value(for folder: URL, files: [URL], load: ([URL]) -> (value: Value, complete: Bool)) -> Value {
        let signature = files.map { file in
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modified = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? -1
            return "\(file.lastPathComponent) \(modified) \(values?.fileSize ?? -1)"
        }
        lock.lock(); defer { lock.unlock() }
        if let hit = entries[folder], hit.signature == signature { return hit.value }
        let (value, complete) = load(files)
        entries[folder] = complete ? (signature, value) : nil
        return value
    }
}
