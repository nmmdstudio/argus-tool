import ArgusCore
import Foundation
import Testing

// Milestone 11 storage module: model wire shapes, daysUntilFull regression
// math, smartctl JSON parsing (NVMe + SATA), bounded directory sizing,
// safe clean-to-Trash (moving, plus traversal / symlink-escape / outside-root
// / root-itself / missing rejections), sampleStorage forecasting, sample()
// metrics, and the remote-action policy (destructive clean is never remote
// for "storage").
//
// No test touches the real Trash: `MovingTrasher` substitutes `CacheTrasher`
// and moves items into a temp directory (ADR-0006 injectable-fixture
// discipline). The only test that reads the real filesystem resolves the
// host's own mounted volumes read-only.

@Suite
struct StorageModuleTests {
    private let day: TimeInterval = 86_400
    private let t0 = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01T00:00:00Z

    // MARK: - Helpers

    /// Test double for `StorageProvider`. Each test owns its instance and
    /// drives it from a single task, so the unchecked Sendable is safe here.
    private final class FakeProvider: StorageProvider, @unchecked Sendable {
        var stubVolumes: [VolumeStatus] = []
        var stubSmart: [SmartHealthSummary] = []
        var stubCaches: [ReclaimableCacheItem] = []

        func volumes() async -> [VolumeStatus] { stubVolumes }
        func smartReadings() async -> [SmartHealthSummary] { stubSmart }
        func scanCaches() async -> [ReclaimableCacheItem] { stubCaches }
    }

    /// Test double for `CacheTrasher` with real move semantics: the item
    /// lands in a temp "trash" directory, so tests can assert the move
    /// happened and nothing was deleted.
    private final class MovingTrasher: CacheTrasher, @unchecked Sendable {
        let trashDirectory: URL
        private(set) var trashed: [URL] = []

        init(trashDirectory: URL) {
            self.trashDirectory = trashDirectory
        }

        func trashItem(at url: URL) throws -> URL {
            trashed.append(url)
            let destination = trashDirectory.appendingPathComponent(url.lastPathComponent, isDirectory: true)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
    }

    private func makeTempDirectory(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArgusStorageTests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Appends path components one at a time (a component containing "/"
    /// would be percent-encoded by `appendingPathComponent`).
    private func path(_ base: URL, _ components: String...) -> URL {
        components.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    /// Canonical form the module uses internally — tests compare against it
    /// so `/var` → `/private/var` symlink resolution cannot flake assertions.
    private func canonical(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    private func expectStorageError(_ expected: StorageError, _ body: () throws -> Void) {
        do {
            try body()
            Issue.record("Expected \(expected), but nothing was thrown")
        } catch let error as StorageError {
            #expect(error == expected)
        } catch {
            Issue.record("Expected \(expected), got \(error)")
        }
    }

    // MARK: - Metadata

    @Test func moduleMetadata() async {
        let module = StorageModule(provider: FakeProvider())
        #expect(module.id == "storage")
        #expect(module.displayName == "Storage")
        #expect(module.sampleInterval == .seconds(1800))
        #expect(module.actions.count == 2)

        let reveal = module.actions[0]
        #expect(reveal.id == "reveal")
        #expect(reveal.title == "Reveal in Finder")
        #expect(reveal.risk == .read)
        #expect(reveal.targetRequired)

        let clean = module.actions[1]
        #expect(clean.id == "clean-cache")
        #expect(clean.title == "Move to Trash")
        #expect(clean.risk == .destructive)
        #expect(clean.targetRequired)

        let availability = await module.availability()
        #expect(availability == .available)
    }

    @Test func destructiveCleanIsNeverRemoteForStorage() {
        let destructiveRW = RemoteActionPolicy.isAllowedRemotely(
            moduleID: "storage", risk: .destructive, permission: .rw
        )
        #expect(destructiveRW == false)
        let destructiveRO = RemoteActionPolicy.isAllowedRemotely(
            moduleID: "storage", risk: .destructive, permission: .ro
        )
        #expect(destructiveRO == false)
        // Sanity: read actions stay allowed even on ro pairings.
        let readRO = RemoteActionPolicy.isAllowedRemotely(
            moduleID: "storage", risk: .read, permission: .ro
        )
        #expect(readRO)
    }

    // MARK: - Models

    @Test func storageModelsRoundTrip() throws {
        let snapshot = StorageSnapshot(
            timestamp: t0,
            volumes: [
                VolumeStatus(
                    name: "Macintosh HD", mountPath: "/",
                    totalBytes: 1_000, availableBytes: 400, usedBytes: 600,
                    freeDaysForecast: 12.5
                ),
            ],
            smart: [
                SmartHealthSummary(
                    deviceName: "/dev/disk0", wearPercent: 7,
                    temperatureC: 36.5, powerOnHours: 12_000, status: "ok"
                ),
            ],
            caches: [
                ReclaimableCacheItem(
                    name: "Xcode DerivedData", path: "/fake/DerivedData",
                    kind: .derivedData, sizeBytes: 1_000
                ),
            ],
            totalReclaimableBytes: 1_000,
            status: "ok",
            summary: "1 volume · 1000 B reclaimable"
        )
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(StorageSnapshot.self, from: data)
        #expect(decoded == snapshot)
    }

    @Test func modelIDsDefaultToNaturalKeys() {
        let volume = VolumeStatus(
            name: "Data", mountPath: "/Volumes/Data",
            totalBytes: 1, availableBytes: 1, usedBytes: 0
        )
        #expect(volume.id == "/Volumes/Data")
        let smart = SmartHealthSummary(deviceName: "/dev/disk0", status: "ok")
        #expect(smart.id == "/dev/disk0")
        let cache = ReclaimableCacheItem(
            name: "Cache", path: "/fake/cache", kind: .homebrew, sizeBytes: 1
        )
        #expect(cache.id == "/fake/cache")
    }

    @Test func cacheKindWireValues() {
        #expect(ReclaimableCacheItem.Kind.derivedData.rawValue == "derivedData")
        #expect(ReclaimableCacheItem.Kind.xcodeSimulators.rawValue == "xcodeSimulators")
        #expect(ReclaimableCacheItem.Kind.homebrew.rawValue == "homebrew")
        #expect(ReclaimableCacheItem.Kind.gradle.rawValue == "gradle")
        #expect(ReclaimableCacheItem.Kind.nodeModules.rawValue == "nodeModules")
        #expect(ReclaimableCacheItem.Kind.docker.rawValue == "docker")
        #expect(ReclaimableCacheItem.Kind.other.rawValue == "other")
    }

    // MARK: - daysUntilFull

    @Test func daysUntilFullDeclining() {
        let history = [
            (t0, UInt64(1_000)),
            (t0.addingTimeInterval(10 * day), UInt64(500)),
        ]
        // Slope -50 bytes/day, latest 500 free → 10 days.
        #expect(StorageModule.daysUntilFull(freeBytesHistory: history) == 10.0)
    }

    @Test func daysUntilFullMultiPointRegression() {
        let history = [
            (t0, UInt64(900)),
            (t0.addingTimeInterval(5 * day), UInt64(600)),
            (t0.addingTimeInterval(10 * day), UInt64(300)),
        ]
        // Collinear points: slope -60/day, latest 300 free → 5 days.
        #expect(StorageModule.daysUntilFull(freeBytesHistory: history) == 5.0)
    }

    @Test func daysUntilFullFlatIsNil() {
        let history = [
            (t0, UInt64(500)),
            (t0.addingTimeInterval(day), UInt64(500)),
        ]
        #expect(StorageModule.daysUntilFull(freeBytesHistory: history) == nil)
    }

    @Test func daysUntilFullGrowingIsNil() {
        let history = [
            (t0, UInt64(500)),
            (t0.addingTimeInterval(day), UInt64(800)),
        ]
        #expect(StorageModule.daysUntilFull(freeBytesHistory: history) == nil)
    }

    @Test func daysUntilFullSingleSampleIsNil() {
        #expect(StorageModule.daysUntilFull(freeBytesHistory: [(t0, UInt64(500))]) == nil)
        #expect(StorageModule.daysUntilFull(freeBytesHistory: []) == nil)
    }

    @Test func daysUntilFullZeroTimeSpanIsNil() {
        let history = [
            (t0, UInt64(500)),
            (t0, UInt64(400)),
        ]
        #expect(StorageModule.daysUntilFull(freeBytesHistory: history) == nil)
    }

    @Test func daysUntilFullAlreadyZeroIsZero() {
        let history = [
            (t0, UInt64(100)),
            (t0.addingTimeInterval(day), UInt64(0)),
        ]
        #expect(StorageModule.daysUntilFull(freeBytesHistory: history) == 0.0)
    }

    // MARK: - SMART parsing

    private let nvmeJSON = """
    {"device":{"name":"/dev/nvme0","type":"nvme"},"model_name":"Apple SSD AP0512R","smart_status":{"passed":true},"nvme_smart_health_information_log":{"percentage_used":7,"temperature":310,"power_on_hours":12000}}
    """

    private let sataJSON = """
    {"device":{"name":"/dev/sda","type":"sat"},"model_name":"Samsung SSD 870","smart_status":{"passed":false},"temperature":{"current":45},"power_on_time":{"hours":30000}}
    """

    @Test func parseSmartctlJSONParsesNVMe() {
        let summaries = StorageModule.parseSmartctlJSON(Data(nvmeJSON.utf8))
        #expect(summaries.count == 1)
        guard let summary = summaries.first else {
            Issue.record("Expected one NVMe summary")
            return
        }
        #expect(summary.deviceName == "/dev/nvme0")
        #expect(summary.id == "/dev/nvme0")
        #expect(summary.wearPercent == 7.0)
        #expect(summary.powerOnHours == 12_000)
        #expect(summary.status == "ok")
        // 310 K → 36.85 °C (floating-point tolerant).
        let temperature = summary.temperatureC ?? -1
        #expect(abs(temperature - 36.85) < 0.01)
    }

    @Test func parseSmartctlJSONParsesSATA() {
        let summaries = StorageModule.parseSmartctlJSON(Data(sataJSON.utf8))
        #expect(summaries.count == 1)
        guard let summary = summaries.first else {
            Issue.record("Expected one SATA summary")
            return
        }
        #expect(summary.deviceName == "/dev/sda")
        #expect(summary.wearPercent == nil) // SATA reports no wear indicator
        #expect(summary.temperatureC == 45.0)
        #expect(summary.powerOnHours == 30_000)
        #expect(summary.status == "fail")
    }

    @Test func parseSmartctlJSONParsesDevicesArray() {
        let payload = "{\"devices\":[\(nvmeJSON),\(sataJSON)]}"
        let summaries = StorageModule.parseSmartctlJSON(Data(payload.utf8))
        #expect(summaries.count == 2)
        let names = summaries.map(\.deviceName)
        #expect(names.contains("/dev/nvme0"))
        #expect(names.contains("/dev/sda"))
    }

    @Test func parseSmartctlJSONMalformedInputNeverCrashes() {
        #expect(StorageModule.parseSmartctlJSON(Data("not json at all".utf8)).isEmpty)
        #expect(StorageModule.parseSmartctlJSON(Data("{}".utf8)).isEmpty)
        #expect(StorageModule.parseSmartctlJSON(Data("[1,2,3]".utf8)).isEmpty)
        #expect(StorageModule.parseSmartctlJSON(Data()).isEmpty)
    }

    // MARK: - Directory sizing

    @Test func directorySizeSumsRegularFilesAndSkipsSymlinks() throws {
        let temp = try makeTempDirectory("sizing")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = FileManager.default

        for name in ["a.bin", "b.bin", "c.bin"] {
            try Data(repeating: 0, count: 100).write(to: temp.appendingPathComponent(name))
        }
        let sub = temp.appendingPathComponent("sub", isDirectory: true)
        try manager.createDirectory(at: sub, withIntermediateDirectories: true)
        for name in ["d.bin", "e.bin"] {
            try Data(repeating: 0, count: 50).write(to: sub.appendingPathComponent(name))
        }
        // A file symlink and a directory symlink — both must be skipped,
        // never followed or double-counted.
        try manager.createSymbolicLink(
            at: temp.appendingPathComponent("link.bin"),
            withDestinationURL: temp.appendingPathComponent("a.bin")
        )
        try manager.createSymbolicLink(
            at: temp.appendingPathComponent("dirLink", isDirectory: true),
            withDestinationURL: sub
        )

        let size = StorageModule.directorySizeBytes(at: temp)
        #expect(size == 400) // 3×100 + 2×50; symlinks contribute nothing
    }

    @Test func directorySizeRespectsMaxEntries() throws {
        let temp = try makeTempDirectory("bounded")
        defer { try? FileManager.default.removeItem(at: temp) }
        for index in 0..<5 {
            try Data(repeating: 0, count: 100).write(
                to: temp.appendingPathComponent("file\(index).bin")
            )
        }
        // Flat directory of equal-size files: any 2 entries sum to 200.
        #expect(StorageModule.directorySizeBytes(at: temp, maxEntries: 2) == 200)
        #expect(StorageModule.directorySizeBytes(at: temp) == 500)
        let missing = StorageModule.directorySizeBytes(
            at: temp.appendingPathComponent("missing", isDirectory: true)
        )
        #expect(missing == 0)
    }

    // MARK: - Safe clean-to-Trash

    @Test func moveCacheToTrashMovesItemInsideRoot() throws {
        let temp = try makeTempDirectory("trash")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = FileManager.default
        let root = temp.appendingPathComponent("root", isDirectory: true)
        let cache = root.appendingPathComponent("DerivedData", isDirectory: true)
        let trash = temp.appendingPathComponent("trash", isDirectory: true)
        try manager.createDirectory(at: cache, withIntermediateDirectories: true)
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: cache.appendingPathComponent("file.txt"))

        let trasher = MovingTrasher(trashDirectory: trash)
        // Captured before the move: URL canonicalization consults the
        // filesystem, so the expected form must be taken while the item
        // still exists (directory trailing slash included).
        let expectedCanonical = canonical(cache)
        let destination = try StorageModule.moveCacheToTrash(
            at: cache, allowedRoots: [root], trasher: trasher
        )

        let expectedDestination = trash.appendingPathComponent("DerivedData", isDirectory: true)
        #expect(destination.standardizedFileURL.path == expectedDestination.standardizedFileURL.path)
        #expect(!manager.fileExists(atPath: cache.path))
        #expect(manager.fileExists(atPath: destination.path))
        let payload = try Data(contentsOf: destination.appendingPathComponent("file.txt"))
        #expect(payload == Data("payload".utf8))
        #expect(trasher.trashed == [expectedCanonical])
    }

    @Test func moveCacheToTrashResolvesInRootSymlink() throws {
        // A symlink inside the root that points elsewhere *inside* the root
        // is fine: the canonical target is what gets moved.
        let temp = try makeTempDirectory("trash-alias")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = FileManager.default
        let root = temp.appendingPathComponent("root", isDirectory: true)
        let realCache = root.appendingPathComponent("realCache", isDirectory: true)
        let trash = temp.appendingPathComponent("trash", isDirectory: true)
        try manager.createDirectory(at: realCache, withIntermediateDirectories: true)
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: realCache.appendingPathComponent("file.txt"))
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try manager.createSymbolicLink(at: alias, withDestinationURL: realCache)

        let trasher = MovingTrasher(trashDirectory: trash)
        // Captured before the move — see moveCacheToTrashMovesItemInsideRoot.
        let expectedCanonical = canonical(realCache)
        let destination = try StorageModule.moveCacheToTrash(
            at: alias, allowedRoots: [root], trasher: trasher
        )
        #expect(trasher.trashed == [expectedCanonical])
        #expect(!manager.fileExists(atPath: realCache.path))
        #expect(manager.fileExists(atPath: destination.path))
    }

    @Test func moveCacheToTrashRejectsMissingTarget() throws {
        let temp = try makeTempDirectory("trash-missing")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = FileManager.default
        let root = temp.appendingPathComponent("root", isDirectory: true)
        let trash = temp.appendingPathComponent("trash", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        let missing = root.appendingPathComponent("nope", isDirectory: true)

        let trasher = MovingTrasher(trashDirectory: trash)
        expectStorageError(.targetMissing(canonical(missing).path)) {
            _ = try StorageModule.moveCacheToTrash(at: missing, allowedRoots: [root], trasher: trasher)
        }
        #expect(trasher.trashed.isEmpty)
    }

    @Test func moveCacheToTrashRejectsRootItself() throws {
        let temp = try makeTempDirectory("trash-root")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = FileManager.default
        let root = temp.appendingPathComponent("root", isDirectory: true)
        let trash = temp.appendingPathComponent("trash", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)

        let trasher = MovingTrasher(trashDirectory: trash)
        expectStorageError(.targetIsAllowedRoot(canonical(root).path)) {
            _ = try StorageModule.moveCacheToTrash(at: root, allowedRoots: [root], trasher: trasher)
        }
        #expect(trasher.trashed.isEmpty)
        #expect(manager.fileExists(atPath: root.path))
    }

    @Test func moveCacheToTrashRejectsOutsideRoot() throws {
        let temp = try makeTempDirectory("trash-outside")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = FileManager.default
        let root = temp.appendingPathComponent("root", isDirectory: true)
        let outside = temp.appendingPathComponent("outside", isDirectory: true)
        let trash = temp.appendingPathComponent("trash", isDirectory: true)
        for directory in [root, outside, trash] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let trasher = MovingTrasher(trashDirectory: trash)
        expectStorageError(.outsideAllowedRoots(canonical(outside).path)) {
            _ = try StorageModule.moveCacheToTrash(at: outside, allowedRoots: [root], trasher: trasher)
        }
        #expect(trasher.trashed.isEmpty)
        #expect(manager.fileExists(atPath: outside.path))
    }

    @Test func moveCacheToTrashRejectsTraversal() throws {
        let temp = try makeTempDirectory("trash-traversal")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = FileManager.default
        let root = temp.appendingPathComponent("root", isDirectory: true)
        let outside = temp.appendingPathComponent("outside", isDirectory: true)
        let trash = temp.appendingPathComponent("trash", isDirectory: true)
        for directory in [root, outside, trash] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        // `root/../outside` canonicalizes to the sibling — it exists, but is
        // not strictly inside the root.
        let traversal = URL(fileURLWithPath: root.path + "/../outside", isDirectory: true)

        let trasher = MovingTrasher(trashDirectory: trash)
        expectStorageError(.outsideAllowedRoots(canonical(outside).path)) {
            _ = try StorageModule.moveCacheToTrash(at: traversal, allowedRoots: [root], trasher: trasher)
        }
        #expect(trasher.trashed.isEmpty)
        #expect(manager.fileExists(atPath: outside.path))
    }

    @Test func moveCacheToTrashRejectsSymlinkEscape() throws {
        let temp = try makeTempDirectory("trash-escape")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = FileManager.default
        let root = temp.appendingPathComponent("root", isDirectory: true)
        let outside = temp.appendingPathComponent("outside", isDirectory: true)
        let trash = temp.appendingPathComponent("trash", isDirectory: true)
        for directory in [root, outside, trash] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("precious".utf8).write(to: outside.appendingPathComponent("file.txt"))
        // Lexically inside the root, but resolves outside it.
        let escape = root.appendingPathComponent("escape", isDirectory: true)
        try manager.createSymbolicLink(at: escape, withDestinationURL: outside)

        let trasher = MovingTrasher(trashDirectory: trash)
        expectStorageError(.outsideAllowedRoots(canonical(outside).path)) {
            _ = try StorageModule.moveCacheToTrash(at: escape, allowedRoots: [root], trasher: trasher)
        }
        #expect(trasher.trashed.isEmpty)
        #expect(manager.fileExists(atPath: outside.appendingPathComponent("file.txt").path))
    }

    @Test func moveCacheToTrashRejectsSiblingPrefixPrefix() throws {
        // "/root/cache" must not match a root of "/root/cache-other" —
        // containment is path-component aware, not a bare string prefix.
        let temp = try makeTempDirectory("trash-prefix")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = FileManager.default
        let root = temp.appendingPathComponent("root", isDirectory: true)
        let sibling = temp.appendingPathComponent("root-other", isDirectory: true)
        let cache = sibling.appendingPathComponent("cache", isDirectory: true)
        let trash = temp.appendingPathComponent("trash", isDirectory: true)
        for directory in [root, cache, trash] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let trasher = MovingTrasher(trashDirectory: trash)
        expectStorageError(.outsideAllowedRoots(canonical(cache).path)) {
            _ = try StorageModule.moveCacheToTrash(at: cache, allowedRoots: [root], trasher: trasher)
        }
        #expect(trasher.trashed.isEmpty)
    }

    // MARK: - Allowed roots

    @Test func defaultAllowedCacheRootsAreParentsOfBuiltInCaches() {
        let home = URL(fileURLWithPath: "/Users/test", isDirectory: true)
        let extra = URL(fileURLWithPath: "/Users/test/projects", isDirectory: true)
        let roots = StorageModule.defaultAllowedCacheRoots(homeDirectory: home, extraRoots: [extra])
        #expect(roots.count == 5)
        #expect(roots.contains(path(home, "Library", "Developer", "Xcode")))
        #expect(roots.contains(path(home, "Library", "Developer", "CoreSimulator")))
        #expect(roots.contains(path(home, "Library", "Caches")))
        #expect(roots.contains(path(home, ".gradle")))
        #expect(roots.last == extra)
    }

    // MARK: - Sampling

    @Test func sampleStorageAggregatesAndForecasts() async {
        let provider = FakeProvider()
        provider.stubVolumes = [
            VolumeStatus(name: "Macintosh HD", mountPath: "/", totalBytes: 1_000, availableBytes: 400, usedBytes: 600),
            VolumeStatus(name: "Data", mountPath: "/Volumes/Data", totalBytes: 2_000, availableBytes: 500, usedBytes: 1_500),
        ]
        provider.stubSmart = [
            SmartHealthSummary(deviceName: "/dev/disk0", wearPercent: 5, temperatureC: 40, powerOnHours: 1_000, status: "ok"),
        ]
        provider.stubCaches = [
            ReclaimableCacheItem(name: "Xcode DerivedData", path: "/fake/DerivedData", kind: .derivedData, sizeBytes: 1_000),
            ReclaimableCacheItem(name: "Gradle Cache", path: "/fake/gradle", kind: .gradle, sizeBytes: 500),
        ]
        let module = StorageModule(provider: provider)

        // First sample: one history point per volume → no forecast yet.
        let first = await module.sampleStorage(now: t0)
        #expect(first.timestamp == t0)
        #expect(first.volumes.count == 2)
        #expect(first.smart.count == 1)
        #expect(first.caches.count == 2)
        #expect(first.totalReclaimableBytes == 1_500)
        #expect(first.status == "ok")
        let firstHasNoForecast = first.volumes.allSatisfy { $0.freeDaysForecast == nil }
        #expect(firstHasNoForecast)

        // Second sample 10 days later: "/" declines 400 → 300 (slope
        // -10/day → 30 days out); "/Volumes/Data" stays flat → nil.
        provider.stubVolumes = [
            VolumeStatus(name: "Macintosh HD", mountPath: "/", totalBytes: 1_000, availableBytes: 300, usedBytes: 700),
            VolumeStatus(name: "Data", mountPath: "/Volumes/Data", totalBytes: 2_000, availableBytes: 500, usedBytes: 1_500),
        ]
        let second = await module.sampleStorage(now: t0.addingTimeInterval(10 * day))
        let rootVolume = second.volumes.first { $0.mountPath == "/" }
        #expect(rootVolume?.freeDaysForecast == 30.0)
        let dataVolume = second.volumes.first { $0.mountPath == "/Volumes/Data" }
        #expect(dataVolume?.freeDaysForecast == nil)
        #expect(second.status == "ok") // 30 days is beyond the 14-day warn line
        #expect(second.summary.contains("2 volumes"))
        #expect(second.summary.contains("reclaimable"))
        #expect(second.summary.contains("disk full in ~30 days"))
    }

    @Test func sampleStorageWarnsOnSoonForecast() async {
        let provider = FakeProvider()
        let module = StorageModule(provider: provider)
        provider.stubVolumes = [
            VolumeStatus(name: "Macintosh HD", mountPath: "/", totalBytes: 1_000, availableBytes: 400, usedBytes: 600),
        ]
        _ = await module.sampleStorage(now: t0)
        provider.stubVolumes = [
            VolumeStatus(name: "Macintosh HD", mountPath: "/", totalBytes: 1_000, availableBytes: 100, usedBytes: 900),
        ]
        // Slope -30/day, latest 100 free → ~3.3 days < 14 → warn.
        let snapshot = await module.sampleStorage(now: t0.addingTimeInterval(10 * day))
        #expect(snapshot.status == "warn")
    }

    @Test func sampleStorageWarnsOnSmartFailure() async {
        let provider = FakeProvider()
        provider.stubSmart = [
            SmartHealthSummary(deviceName: "/dev/sda", status: "fail"),
        ]
        let module = StorageModule(provider: provider)
        let snapshot = await module.sampleStorage(now: t0)
        #expect(snapshot.status == "warn")
    }

    @Test func sampleProducesTypedMetrics() async throws {
        let provider = FakeProvider()
        provider.stubVolumes = [
            VolumeStatus(name: "A", mountPath: "/", totalBytes: 1_000, availableBytes: 400, usedBytes: 600),
            VolumeStatus(name: "B", mountPath: "/Volumes/B", totalBytes: 2_000, availableBytes: 100, usedBytes: 1_900),
        ]
        provider.stubCaches = [
            ReclaimableCacheItem(name: "Cache", path: "/fake/cache", kind: .other, sizeBytes: 2_000),
        ]
        let module = StorageModule(provider: provider)
        let snapshot = try await module.sample()
        #expect(snapshot.moduleID == "storage")
        #expect(snapshot.metrics["reclaimableBytes"] == .number(2_000))
        #expect(snapshot.metrics["minVolumeAvailableBytes"] == .number(100))
        // First sample after launch: no history → no forecast metric.
        #expect(snapshot.metrics["soonestFullDays"] == nil)
        #expect(snapshot.status == "ok")
    }

    @Test func sampleIncludesSoonestFullDaysWhenForecastExists() async throws {
        let provider = FakeProvider()
        let module = StorageModule(provider: provider)
        let now = Date()
        // Perfectly linear decline 400 → 300 → 200 over 20 days; sample()
        // adds the third point at ~now.
        provider.stubVolumes = [
            VolumeStatus(name: "A", mountPath: "/", totalBytes: 1_000, availableBytes: 400, usedBytes: 600),
        ]
        _ = await module.sampleStorage(now: now.addingTimeInterval(-20 * day))
        provider.stubVolumes = [
            VolumeStatus(name: "A", mountPath: "/", totalBytes: 1_000, availableBytes: 300, usedBytes: 700),
        ]
        _ = await module.sampleStorage(now: now.addingTimeInterval(-10 * day))
        provider.stubVolumes = [
            VolumeStatus(name: "A", mountPath: "/", totalBytes: 1_000, availableBytes: 200, usedBytes: 800),
        ]
        let snapshot = try await module.sample()
        let soonest = snapshot.metrics["soonestFullDays"]
        guard case let .number(days)? = soonest else {
            Issue.record("soonestFullDays was not .number: \(String(describing: soonest))")
            return
        }
        // ~20 days out; tolerance covers the milliseconds between `now`
        // and the real sampling instant.
        #expect(abs(days - 20) < 0.5)
    }

    // MARK: - System provider

    @Test func systemProviderScansBuiltInCachesUnderHome() async throws {
        let temp = try makeTempDirectory("provider")
        defer { try? FileManager.default.removeItem(at: temp) }
        let manager = FileManager.default

        let derivedData = path(temp, "Library", "Developer", "Xcode", "DerivedData")
        try manager.createDirectory(at: derivedData, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 128).write(to: derivedData.appendingPathComponent("cache.bin"))

        let nodeModules = path(temp, "projects", "app", "node_modules")
        try manager.createDirectory(at: nodeModules, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 64).write(to: nodeModules.appendingPathComponent("index.js"))

        // Empty cache directory → nothing reclaimable → skipped.
        let emptyCache = path(temp, "Library", "Caches", "Homebrew")
        try manager.createDirectory(at: emptyCache, withIntermediateDirectories: true)

        let provider = SystemStorageProvider(
            homeDirectory: temp,
            nodeModulesDirectories: [nodeModules]
        )
        let caches = await provider.scanCaches()
        #expect(caches.count == 2)
        let kinds = caches.map(\.kind)
        #expect(kinds.contains(.derivedData))
        #expect(kinds.contains(.nodeModules))
        let derived = caches.first { $0.kind == .derivedData }
        #expect(derived?.sizeBytes == 128)
        let nodeItem = caches.first { $0.kind == .nodeModules }
        #expect(nodeItem?.sizeBytes == 64)
        #expect(nodeItem?.name == "app/node_modules")
    }

    @Test func systemProviderReadsRealVolumes() async {
        let provider = SystemStorageProvider()
        let volumes = await provider.volumes()
        #expect(!volumes.isEmpty)
        let allPositive = volumes.allSatisfy { $0.totalBytes > 0 }
        #expect(allPositive)
        let sorted = volumes.map(\.mountPath) == volumes.map(\.mountPath).sorted()
        #expect(sorted)
    }
}
