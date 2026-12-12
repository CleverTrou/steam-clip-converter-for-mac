import XCTest
@testable import SteamClipConverter

final class SteamTimelineTests: XCTestCase {

    // MARK: - Protobuf encoding for fixtures

    private func varint(_ value: UInt64) -> Data {
        var value = value, out = Data()
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            out.append(byte)
        } while value != 0
        return out
    }
    private func field(_ number: Int, _ value: UInt64) -> Data { varint(UInt64(number << 3)) + varint(value) }
    private func field(_ number: Int, _ bytes: Data) -> Data { varint(UInt64(number << 3 | 2)) + varint(UInt64(bytes.count)) + bytes }
    private func field(_ number: Int, _ string: String) -> Data { field(number, Data(string.utf8)) }

    /// Mirrors the shape of a real gamerecording.pb: timeline id, app ID, start,
    /// length, and per-recording folder, offset and length (plus fields we ignore).
    private func index(timeline: String, recordings: [(String, UInt64)]) -> Data {
        var body = field(1, timeline) + field(2, 250820) + field(3, 1_786_897_855) + field(4, 125_192)
        for (folder, offset) in recordings {
            body += field(5, field(1, folder) + field(2, offset) + field(3, 82_551) + field(4, 3) + field(9, 514_401_527))
        }
        return field(1, body)
    }

    // MARK: - Index

    func testIndexMapsEachRecordingToItsTimelineAndOffset() {
        let data = index(timeline: "timeline_A", recordings: [("bg_1", 7_365), ("bg_2", 38_124)])
        let parsed = SteamTimeline.parseIndex(data)
        XCTAssertEqual(parsed["bg_1"], .init(timelineID: "timeline_A", offset: 7_365))
        XCTAssertEqual(parsed["bg_2"], .init(timelineID: "timeline_A", offset: 38_124))
    }

    func testIndexToleratesTruncatedData() {
        let data = index(timeline: "timeline_A", recordings: [("bg_1", 7_365)])
        XCTAssertTrue(SteamTimeline.parseIndex(data.prefix(data.count - 3)).isEmpty)
    }

    // MARK: - Timeline JSON

    private func timeline(_ entries: String, end: Int = 2_000_000) throws -> SteamTimeline.Timeline {
        let json = #"{"daterecorded":"1790731591","starttime":"0","endtime":"\#(end)","entries":[\#(entries)]}"#
        return try XCTUnwrap(SteamTimeline.Timeline(data: Data(json.utf8)))
    }

    /// Trimmed from a real Left 4 Dead 2 session.
    func testEventsScreenshotsAndMapNamesBecomeMarkers() throws {
        let parsed = try timeline("""
          {"id":"1","time":"61252","type":"gamemode","mode":2},
          {"id":"2","time":"221435","type":"state_description","title":"\\"Dead Center\\" - 1: Hotel"},
          {"id":"4","time":"367639","type":"event","title":"A Hunter pounced on you!","description":"",
           "icon":"steam_combat","priority":1000,"duration":"0","possible_clip":2},
          {"id":"9","time":"662858","type":"event","title":"You used First Aid","description":"",
           "icon":"steam_heart","priority":1000,"duration":"5000","possible_clip":2},
          {"id":"18","time":"1190501","type":"state_description","title":""},
          {"id":"20","time":"1235543","type":"screenshot","icon":"steam_screenshot","priority":1000,"handle":1},
          {"id":"99","time":"1240000","type":"error","description":"#GameRecording_RecordingFailed"}
        """)
        XCTAssertEqual(parsed.entries.map(\.title),
                       [#""Dead Center" - 1: Hotel"#, "A Hunter pounced on you!", "You used First Aid", "Screenshot"])
        XCTAssertEqual(parsed.entries.map(\.time), [221_435, 367_639, 662_858, 1_235_543])
        XCTAssertEqual(parsed.entries[2].duration, 5000)
    }

    /// Trimmed from a real Half-Life 2 session: the title and description
    /// together make the name, and states that only last through a load
    /// screen, repeat, or echo the chapter event are dropped.
    func testDescriptionsJoinTitlesAndTransientStatesAreDropped() throws {
        let parsed = try timeline("""
          {"id":"31","time":"78531","type":"gamemode","mode":2},
          {"id":"32","time":"78531","type":"state_description","title":"Loading..."},
          {"id":"36","time":"79342","type":"phase","duration":"780406","phase_id":"#hl2_chapter1_title"},
          {"id":"35","time":"79342","type":"event","title":"New Chapter","description":"POINT INSERTION",
           "icon":"steam_bookmark","priority":40,"duration":"0","possible_clip":1},
          {"id":"38","time":"80481","type":"state_description","title":"POINT INSERTION"},
          {"id":"39","time":"99478","type":"event","title":"Meet Gman",
           "description":"Rise and shine, Mr. Freeman. Rise and shine. ","icon":"npc_gman","priority":40},
          {"id":"47","time":"454509","type":"state_description","title":"Loading..."},
          {"id":"49","time":"455670","type":"state_description","title":"POINT INSERTION"},
          {"id":"72","time":"898935","type":"event","title":"Achievement Progress",
           "description":"Lambda Locator (1/45)","icon":"steam_achievement","priority":40}
        """)
        XCTAssertEqual(parsed.entries.map(\.title), [
            "New Chapter: POINT INSERTION",
            "Meet Gman: Rise and shine, Mr. Freeman. Rise and shine.",
            "Achievement Progress: Lambda Locator (1/45)",
        ])
    }

    func testALongStateThatNoEventNamesIsKept() throws {
        let parsed = try timeline("""
          {"time":"18750","type":"state_description","title":"In Menus"},
          {"time":"20290","type":"state_description","title":"Loading..."},
          {"time":"22403","type":"state_description","title":"In Menus"}
        """, end: 78_531)
        XCTAssertEqual(parsed.entries.map(\.title), ["In Menus"])
        XCTAssertEqual(parsed.entries.map(\.time), [22_403])
    }

    /// Not yet seen in a real file: Steam's own marker, named by a token.
    func testTokenOnlyEntriesAreMadeReadable() throws {
        let parsed = try timeline(##"{"time":"9000","type":"usermarker","description":"#GameRecording_UserMarker"}"##)
        XCTAssertEqual(parsed.entries.map(\.title), ["User marker"])
    }

    /// From a real Half-Life 2: VR Mod session: unlocks carry only an API name.
    func testAchievementUnlocksBecomeMarkers() throws {
        let parsed = try timeline("""
          {"id":"1","time":"759386","type":"achievement","achievement_name":"HL2_HIT_CANCOP_WITHCAN"},
          {"id":"3","time":"2065349","type":"achievement","achievement_name":"HL2_GET_CROWBAR"},
          {"id":"4","time":"2065350","type":"achievement"}
        """, end: 6_226_856)
        XCTAssertEqual(parsed.entries.map(\.title),
                       ["Achievement: HL2_HIT_CANCOP_WITHCAN", "Achievement: HL2_GET_CROWBAR"])
        XCTAssertEqual(parsed.entries.map(\.achievement), ["HL2_HIT_CANCOP_WITHCAN", "HL2_GET_CROWBAR"])
    }

    func testReadableTurnsTokensIntoSentences() {
        XCTAssertEqual(SteamTimeline.readable("#GameRecording_RecordingFailed"), "Recording failed")
        XCTAssertEqual(SteamTimeline.readable("#Timeline_UserMarker"), "User marker")
        XCTAssertEqual(SteamTimeline.readable("Boss defeated"), "Boss defeated")
    }

    // MARK: - Placing events in a clip

    func testMarkersAreRelativeToTheClipAndClippedToIt() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "timeline-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let clipFolder = root.appending(path: "video/bg_250820_20260816_163133")
        try FileManager.default.createDirectory(at: clipFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "timelines"), withIntermediateDirectories: true)

        // The clip starts 38.124 s into the session and runs 82.5 s.
        try index(timeline: "timeline_S", recordings: [("bg_250820_20260816_163133", 38_124)])
            .write(to: root.appending(path: "gamerecording.pb"))
        try Data("""
        {"starttime":"0","entries":[
          {"time":"10000","type":"event","title":"Before the clip"},
          {"time":"30000","duration":"20000","type":"event","title":"Spans the clip start"},
          {"time":"48124","type":"event","title":"Ten seconds in"},
          {"time":"200000","type":"event","title":"After the clip"}
        ]}
        """.utf8).write(to: root.appending(path: "timelines/timeline_S.json"))

        let clip = Clip(id: "bg_250820_20260816_163133", url: clipFolder, appID: "250820", recordedAt: nil,
                        kind: .background, duration: 82.5, segmentDuration: 3, videoSegmentCount: 28,
                        byteSize: 0, probe: nil, gameName: nil)
        let markers = SteamTimeline.markers(for: clip, achievements: [:])
        XCTAssertEqual(markers.map(\.title), ["Spans the clip start", "Ten seconds in"])
        XCTAssertEqual(markers[0].time, 0)
        XCTAssertEqual(markers[1].time, 10, accuracy: 0.001)
    }

    func testAchievementMarkersUseDisplayNamesWhenKnown() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "timeline-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let clipFolder = root.appending(path: "video/bg_658920_20261028_185202")
        try FileManager.default.createDirectory(at: clipFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "timelines"), withIntermediateDirectories: true)

        try index(timeline: "timeline_V", recordings: [("bg_658920_20261028_185202", 19_056)])
            .write(to: root.appending(path: "gamerecording.pb"))
        try Data("""
        {"starttime":"0","entries":[
          {"time":"759386","type":"achievement","achievement_name":"HL2_HIT_CANCOP_WITHCAN"},
          {"time":"2065349","type":"achievement","achievement_name":"HL2_GET_CROWBAR"}
        ]}
        """.utf8).write(to: root.appending(path: "timelines/timeline_V.json"))

        let clip = Clip(id: "bg_658920_20261028_185202", url: clipFolder, appID: "658920", recordedAt: nil,
                        kind: .background, duration: 6205, segmentDuration: 3, videoSegmentCount: 2069,
                        byteSize: 0, probe: nil, gameName: nil)
        let markers = SteamTimeline.markers(for: clip, achievements: ["HL2_GET_CROWBAR": "Trusty Hardware"])
        XCTAssertEqual(markers.map(\.title), ["Achievement: HL2_HIT_CANCOP_WITHCAN", "Achievement: Trusty Hardware"])
        XCTAssertEqual(markers[0].time, 740.33, accuracy: 0.001)
    }

    // MARK: - Archived index versions

    /// An archive in the shape an uploader leaves it: `<parent>/<library>/`
    /// holding Steam's files, `<parent>/.index-history/<library>/` beside it.
    private struct Archive {
        let parent: URL
        var library: URL { parent.appending(path: "steam-lib") }
        var history: URL { parent.appending(path: ".index-history/steam-lib") }

        init() throws {
            parent = FileManager.default.temporaryDirectory.appending(path: "history-test-\(UUID().uuidString)")
            for folder in ["steam-lib/timelines", ".index-history/steam-lib"] {
                try FileManager.default.createDirectory(at: parent.appending(path: folder), withIntermediateDirectories: true)
            }
        }

        /// A recording with a timeline holding one event 50 s into the session.
        func clip(_ id: String, timeline: String) throws -> Clip {
            let folder = library.appending(path: "video/\(id)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(#"{"starttime":"0","entries":[{"time":"50000","type":"event","title":"Event"}]}"#.utf8)
                .write(to: library.appending(path: "timelines/\(timeline).json"))
            return Clip(id: id, url: folder, appID: "250820", recordedAt: nil, kind: .background, duration: 60,
                        segmentDuration: 3, videoSegmentCount: 20, byteSize: 0, probe: nil, gameName: nil)
        }
    }

    func testARecordingMissingFromTheIndexIsPlacedFromItsNewestArchivedVersion() throws {
        let archive = try Archive()
        defer { try? FileManager.default.removeItem(at: archive.parent) }
        let old = try archive.clip("bg_250820_20261101_100000", timeline: "timeline_old")
        let current = try archive.clip("bg_250820_20261211_200000", timeline: "timeline_new")

        // Steam's current index has dropped the old recording.
        try index(timeline: "timeline_new", recordings: [(current.id, 0)])
            .write(to: archive.library.appending(path: "gamerecording.pb"))
        // Two archived versions list it. The newer one, by the UTC time in
        // the name, has the right offset; the older one has a stale one.
        try index(timeline: "timeline_old", recordings: [(old.id, 1_000)])
            .write(to: archive.history.appending(path: "gamerecording-20261101-100500-aaaa.pb"))
        try index(timeline: "timeline_old", recordings: [(old.id, 20_000)])
            .write(to: archive.history.appending(path: "gamerecording-20261102-090000-bbbb.pb"))
        // Not a version: must be ignored even though it would sort last.
        try index(timeline: "timeline_old", recordings: [(old.id, 45_000)])
            .write(to: archive.history.appending(path: "gamerecording-zz-notes.pb"))

        XCTAssertEqual(SteamTimeline.markers(for: old, achievements: [:]).map(\.time), [30])
        XCTAssertEqual(SteamTimeline.markers(for: current, achievements: [:]).map(\.time), [50])
    }

    func testTheCurrentIndexWinsOverArchivedVersions() throws {
        let archive = try Archive()
        defer { try? FileManager.default.removeItem(at: archive.parent) }
        let clip = try archive.clip("bg_250820_20261211_200000", timeline: "timeline_A")
        try index(timeline: "timeline_A", recordings: [(clip.id, 10_000)])
            .write(to: archive.library.appending(path: "gamerecording.pb"))
        try index(timeline: "timeline_A", recordings: [(clip.id, 40_000)])
            .write(to: archive.history.appending(path: "gamerecording-20261212-000000-cccc.pb"))

        XCTAssertEqual(SteamTimeline.markers(for: clip, achievements: [:]).map(\.time), [40])
    }

    /// Each step changes the archive after a lookup has already cached it.
    func testTheCachedHistoryFollowsChangesToTheArchive() throws {
        let archive = try Archive()
        defer { try? FileManager.default.removeItem(at: archive.parent) }
        let clip = try archive.clip("bg_250820_20261101_100000", timeline: "timeline_B")
        func times() -> [Double] { SteamTimeline.markers(for: clip, achievements: [:]).map(\.time) }

        let first = archive.history.appending(path: "gamerecording-20261101-100500-dddd.pb")
        try index(timeline: "timeline_B", recordings: [(clip.id, 0)]).write(to: first)
        XCTAssertEqual(times(), [50])

        // A newer version is added.
        let second = archive.history.appending(path: "gamerecording-20261102-100500-eeee.pb")
        try index(timeline: "timeline_B", recordings: [(clip.id, 20_000)]).write(to: second)
        XCTAssertEqual(times(), [30])

        // The newest is rewritten under the same name, with the same size.
        try index(timeline: "timeline_B", recordings: [(clip.id, 40_000)]).write(to: second)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: second.path(percentEncoded: false))
        XCTAssertEqual(times(), [10])
    }

    /// A version that can't be read yet, such as a cloud file still
    /// downloading, is retried on the next lookup even though nothing about
    /// the file changed in between.
    func testAnUnreadableVersionIsRetried() throws {
        let archive = try Archive()
        defer { try? FileManager.default.removeItem(at: archive.parent) }
        let clip = try archive.clip("bg_250820_20261101_100000", timeline: "timeline_C")
        let file = archive.history.appending(path: "gamerecording-20261101-100500-ffff.pb")
        try index(timeline: "timeline_C", recordings: [(clip.id, 0)]).write(to: file)
        let path = file.path(percentEncoded: false)

        // chmod changes neither the modification date nor the size.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        XCTAssertTrue(SteamTimeline.markers(for: clip, achievements: [:]).isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        XCTAssertEqual(SteamTimeline.markers(for: clip, achievements: [:]).map(\.time), [50])
    }

    func testHistoryNamesMatchOnlyTimestampedVersions() {
        XCTAssertTrue(SteamTimeline.isHistoryName("gamerecording-20261211-220512-3fa9c0d1e2b4.pb"))
        XCTAssertFalse(SteamTimeline.isHistoryName("gamerecording.pb"))
        XCTAssertFalse(SteamTimeline.isHistoryName("gamerecording-20261211-220512-3fa9.pb.partial"))
        XCTAssertFalse(SteamTimeline.isHistoryName(".gamerecording-20261211-220512-3fa9.pb"))
    }

    // MARK: - Achievement schema

    /// Binary KeyValues: type byte, NUL-terminated key, value; 8 closes a section.
    private func kvString(_ key: String, _ value: String) -> Data { Data([1]) + Data(key.utf8) + Data([0]) + Data(value.utf8) + Data([0]) }
    private func kvInt(_ key: String, _ value: UInt8) -> Data { Data([2]) + Data(key.utf8) + Data([0, value, 0, 0, 0]) }
    private func kvSection(_ key: String, _ body: Data...) -> Data { Data([0]) + Data(key.utf8) + Data([0]) + body.reduce(Data(), +) + Data([8]) }

    /// Mirrors the shape of a real UserGameStatsSchema_658920.bin.
    func testSchemaMapsAPINamesToEnglishDisplayNames() {
        func bit(_ n: String, _ api: String, _ name: String) -> Data {
            kvSection(n, kvString("name", api),
                      kvSection("display", kvSection("name", kvString("english", name), kvString("token", "NEW_ACHIEVEMENT_1_7_NAME")),
                                kvSection("desc", kvString("english", "Hit the trashcan cop with the can."))),
                      kvString("hidden", "1"), kvInt("bit", 7))
        }
        let data = kvSection("658920",
                             kvSection("stats", kvSection("1", kvInt("type", 4),
                                                          kvSection("bits", bit("7", "HL2_HIT_CANCOP_WITHCAN", "Defiant"),
                                                                    bit("11", "HL2_GET_CROWBAR", "Trusty Hardware"),
                                                                    bit("12", "HL2_UNNAMED", " ")))),
                             kvString("version", "12"), kvString("gamename", "Half-Life 2: VR")) + Data([8])
        let names = AchievementSchema.parse(data)
        XCTAssertEqual(names, ["HL2_HIT_CANCOP_WITHCAN": "Defiant", "HL2_GET_CROWBAR": "Trusty Hardware"])
        // A truncated file keeps the entries before the cut and invents none.
        let partial = AchievementSchema.parse(data.prefix(data.count / 2))
        XCTAssertFalse(partial.isEmpty)
        XCTAssertTrue(partial.allSatisfy { names[$0.key] == $0.value })
    }

    func testNoTimelineMeansNoMarkers() {
        let clip = Clip(id: "bg_1_20260101_000000", url: URL(fileURLWithPath: "/nonexistent/video/bg_1_20260101_000000"),
                        appID: "1", recordedAt: nil, kind: .background, duration: 10, segmentDuration: 3,
                        videoSegmentCount: 4, byteSize: 0, probe: nil, gameName: nil)
        XCTAssertTrue(SteamTimeline.markers(for: clip).isEmpty)
    }
}
