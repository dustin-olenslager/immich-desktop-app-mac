import FileProvider
import Foundation

/// What the sync asks the server. `ImmichClient` answers; tests use a fake.
protocol RemoteLibrary: Sendable {
    func changedAssets(since: Date, page: Int) async throws -> RemoteChangePage
    func remoteAsset(id: String) async throws -> RemoteAsset?
    func monthBuckets() async throws -> [ImmichTimeBucket]
    func albums() async throws -> [ImmichAlbum]
    func people() async throws -> [ImmichPerson]
    func personAssetCount(id: String) async throws -> Int
    func assets(inMonth month: String, takenBefore: String?, page: Int, size: Int) async throws -> ImmichClient.AssetPage
    func assets(inAlbum albumId: String, page: Int, size: Int) async throws -> ImmichClient.AssetPage
    func assets(forPerson personId: String, page: Int, size: Int) async throws -> ImmichClient.AssetPage
    func assets(inCity city: String, country: String, page: Int, size: Int) async throws -> ImmichClient.AssetPage
}

extension ImmichClient: RemoteLibrary {
    func changedAssets(since: Date, page: Int) async throws -> RemoteChangePage {
        try await changedAssets(since: since, page: page, size: 1000)
    }
}

/// Brings changes made in other Immich clients to Finder. The app wakes the working set
/// every minute; each pass asks the server what changed, compares counts to notice what
/// that answer leaves out, and reads again only the folders that differ. Progress is
/// stored, so a long catch-up continues after a restart.
actor RemoteSync {
    struct Options: Sendable {
        var timeline = true, albums = true, people = true, places = true
        var albumGrouping = AppConfig.FolderGroupingMode.never
        var personGrouping = AppConfig.FolderGroupingMode.never
        var placeGrouping = AppConfig.FolderGroupingMode.never

        static var current: Options {
            Options(timeline: AppConfig.showTimeline, albums: AppConfig.showAlbums,
                    people: AppConfig.showPersons, places: AppConfig.showPlaces,
                    albumGrouping: AppConfig.albumGroupingMode, personGrouping: AppConfig.personGroupingMode,
                    placeGrouping: AppConfig.placeGroupingMode)
        }
    }

    private static let registryLock = NSLock()
    private static var registry: [ObjectIdentifier: RemoteSync] = [:]

    static func shared(client: ImmichClient, cache: AssetMetadataCache) -> RemoteSync {
        registryLock.withLock {
            let key = ObjectIdentifier(cache)
            if let sync = registry[key] { return sync }
            let sync = RemoteSync(library: client, cache: cache)
            registry[key] = sync
            return sync
        }
    }

    /// Finder asks often, and a finished pass causes one more question.
    private static let minimumInterval: TimeInterval = 20
    /// Re-reads a little so that nothing saved while a pass ran is skipped.
    private static let overlap: TimeInterval = 5 * 60
    private static let peopleInterval: TimeInterval = 15 * 60
    private static let maximumChangePages = 20
    private static let pagesPerPass = 10
    /// Finder waits for a pass, and late pages of a huge month are slow on the server.
    private static let passDuration: Duration = .seconds(5)
    private static let pageSize = 1000
    private static let peoplePerPass = 5

    private let library: any RemoteLibrary
    private let cache: AssetMetadataCache
    private let now: @Sendable () -> Date
    private var isRunning = false
    private var hasMoreWork = false
    private var lastRun: Date?
    private var lastPeopleCheck: Date?
    private var nextPerson = 0

    init(library: any RemoteLibrary, cache: AssetMetadataCache, now: @escaping @Sendable () -> Date = { Date() }) {
        self.library = library
        self.cache = cache
        self.now = now
    }

    /// Runs inside the caller's cache request. An unreachable server must not stop
    /// Finder from receiving local changes, so only cancellation is passed on.
    func run(options: Options) async throws {
        if isRunning { return }
        if !hasMoreWork, let lastRun, now().timeIntervalSince(lastRun) < Self.minimumInterval { return }
        isRunning = true
        defer { isRunning = false }
        do {
            hasMoreWork = try await pass(options)
            if hasMoreWork { try await cache.requestAnotherPass() }
        } catch {
            hasMoreWork = false
            lastRun = now()
            if Self.isCancellation(error) { throw error }
            fpLog.error("library sync stopped, retrying later: \(error.localizedDescription, privacy: .public)")
        }
        lastRun = now()
    }

    /// True when queued work is left.
    private func pass(_ options: Options) async throws -> Bool {
        try await applyChanges()
        if options.timeline {
            let buckets = try await library.monthBuckets()
            try await cache.compareMonths(Dictionary(
                buckets.map { (String($0.timeBucket.prefix(7)), $0.count) }, uniquingKeysWith: +))
        }
        if options.albums {
            let albums = try await library.albums()
            try await cache.compareFolders(albums.map {
                .init(identifier: ItemID.album($0.id), name: $0.albumName,
                      mark: "\($0.updatedAt ?? "")|\($0.assetCount ?? -1)", count: $0.assetCount)
            }, kind: .album, in: .rootContainer)
        }
        if options.people { try await comparePeople() }
        return try await workThroughJobs(options)
    }

    private func applyChanges() async throws {
        guard let since = try await cache.syncedUntil() else {
            // Nothing to compare with yet. The counts find what is out of date.
            let date = try await library.changedAssets(since: now(), page: 1).serverDate
            try await cache.scanOpenedCities()
            try await cache.setSyncedUntil(date.addingTimeInterval(-Self.overlap))
            return
        }
        var next: Int? = 1
        var serverDate: Date?
        while let page = next {
            try Task.checkCancellation()
            guard page <= Self.maximumChangePages else {
                try await cache.rescanEverything()
                break
            }
            let result = try await library.changedAssets(since: since, page: page)
            serverDate = serverDate ?? result.serverDate
            try await cache.apply(result.assets)
            next = result.nextPage
        }
        if let serverDate {
            try await cache.setSyncedUntil(max(since, serverDate.addingTimeInterval(-Self.overlap)))
        }
    }

    /// Recognizing a face does not mark its Asset as changed, so people are compared by
    /// count, a few opened folders at a time.
    private func comparePeople() async throws {
        do {
            if lastPeopleCheck.map({ now().timeIntervalSince($0) >= Self.peopleInterval }) ?? true {
                let people = try await library.people()
                try await cache.compareFolders(people.map {
                    .init(identifier: ItemID.person($0.id), name: $0.name ?? "")
                }, kind: .person, in: ItemID.persons)
                lastPeopleCheck = now()
            }
            let opened = try await cache.openedPeople()
            for _ in 0..<min(Self.peoplePerPass, opened.count) {
                nextPerson = (nextPerson + 1) % opened.count
                let raw = opened[nextPerson]
                let id = ItemID(NSFileProviderItemIdentifier(rawValue: raw)).value
                try await cache.comparePerson(raw, count: library.personAssetCount(id: id))
            }
        } catch where error is DecodingError || (error as? URLError)?.code == .badServerResponse {
            // The API key may lack the people permissions; the rest still syncs.
            fpLog.error("people not synced: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func workThroughJobs(_ options: Options) async throws -> Bool {
        var budget = Self.pagesPerPass
        let deadline = ContinuousClock.now + Self.passDuration
        while let job = try await cache.nextJob() {
            guard budget > 0, ContinuousClock.now < deadline else { return true }
            try Task.checkCancellation()
            do {
                budget -= ItemID(job.container).kind == .month
                    ? try await scanMonth(job) : try await readFolder(job, options: options)
            } catch let error as URLError where error.code == .badServerResponse {
                // Comparing again will queue it again; do not hold up the others.
                fpLog.error("folder not synced: \(error.localizedDescription, privacy: .public)")
                try await cache.dropJob(job.container)
                budget -= 1
            }
        }
        return false
    }

    /// Both return the number of requests worth counting.
    private func scanMonth(_ job: AssetMetadataCache.SyncJob) async throws -> Int {
        if job.page > 0 {
            let result = try await library.assets(
                inMonth: ItemID(job.container).value, takenBefore: job.takenBefore,
                page: job.page, size: Self.pageSize)
            var (nextPage, takenBefore) = (result.nextPage, job.takenBefore)
            // Immich gets slower with every page, so continue from the oldest Asset read
            // instead, unless the whole page was taken at the same moment.
            if nextPage != nil, let oldest = result.assets.last?.fileCreatedAt.flatMap(Self.justAfter),
               takenBefore.map({ oldest < $0 }) ?? true {
                (nextPage, takenBefore) = (1, oldest)
            }
            try await cache.recordScan(of: job.container, assets: result.assets,
                                       nextPage: nextPage, takenBefore: takenBefore)
            return 1
        }
        let unseen = try await cache.unseenAssets(in: job.container, limit: 100)
        guard !unseen.isEmpty else {
            try await cache.finishScan(of: job.container)
            return 0
        }
        var answers: [String: RemoteAsset?] = [:]
        for start in stride(from: 0, to: unseen.count, by: 8) {
            let library = library
            try await withThrowingTaskGroup(of: (String, RemoteAsset?).self) { group in
                for id in unseen[start..<min(start + 8, unseen.count)] {
                    group.addTask { (id, try await library.remoteAsset(id: id)) }
                }
                for try await (id, answer) in group { answers.updateValue(answer, forKey: id) }
            }
        }
        try await cache.resolve(answers, in: job.container)
        return 1
    }

    private func readFolder(_ job: AssetMetadataCache.SyncJob, options: Options) async throws -> Int {
        let id = ItemID(job.container)
        var (assets, pages) = try await allAssets(in: id)
        if pages > 1, try await cache.hasItems(below: job.container, missingFrom: Set(assets.map(\.id))) {
            // A page boundary may have shifted past an Asset: only what is missing twice is gone.
            let again = try await allAssets(in: id)
            let known = Set(again.assets.map(\.id))
            assets = again.assets + assets.filter { !known.contains($0.id) }
            pages += again.pages
        }
        let grouping: AppConfig.FolderGroupingMode
        switch id.kind {
        case .album: grouping = options.albumGrouping
        case .person: grouping = options.personGrouping
        default: grouping = options.placeGrouping
        }
        try await cache.replaceContents(
            of: job.container,
            with: ItemEnumerator.layout(base: job.container, assets: assets, groupingMode: grouping),
            mark: job.mark)
        return pages
    }

    private func allAssets(in id: ItemID) async throws -> (assets: [ImmichAsset], pages: Int) {
        var assets: [ImmichAsset] = []
        var known = Set<String>()
        var pages = 0
        var next: Int? = 1
        while let page = next {
            try Task.checkCancellation()
            let result: ImmichClient.AssetPage
            switch id.kind {
            case .album: result = try await library.assets(inAlbum: id.value, page: page, size: Self.pageSize)
            case .person: result = try await library.assets(forPerson: id.value, page: page, size: Self.pageSize)
            case .city:
                guard let (country, city) = id.cityComponents else { throw URLError(.badServerResponse) }
                result = try await library.assets(inCity: city, country: country, page: page, size: Self.pageSize)
            default: throw URLError(.badServerResponse)
            }
            assets += result.assets.filter { known.insert($0.id).inserted }
            pages += 1
            next = result.nextPage
        }
        return (assets, pages)
    }

    /// The server may keep finer times than it reports; a millisecond more skips nothing.
    static func justAfter(_ date: String) -> String? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: date).map { formatter.string(from: $0.addingTimeInterval(0.001)) }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}
