import SwiftUI

/// Files the server's nightly check found missing or changed. Read-only: repairing needs
/// another copy of the file, which only the user can judge.
struct LibraryHealthView: View {
    let loader: ThumbnailLoader
    var monitor = LibraryHealthMonitor.shared

    @State private var kind: HealthReportItem.Kind = .missing
    @State private var items: [HealthReportItem]?
    @State private var next: String?
    @State private var failure: String?
    @State private var isChecking = false

    var body: some View {
        Group {
            if let failure {
                ContentUnavailableView {
                    Label("Couldn't Check the Library", systemImage: "exclamationmark.triangle")
                } description: { Text(failure) } actions: {
                    Button("Retry") { Task { await load() } }
                }
            } else if let health = monitor.health, health.problems == 0 {
                ContentUnavailableView("No Problems Found", systemImage: "checkmark.circle",
                                       description: Text("Every file the server has checked is there and unchanged. It checks again every night."))
            } else if let health = monitor.health, let items {
                list(health, items)
            } else {
                ProgressView("Reading the Server's Report…")
            }
        }
        .task(id: kind) { await load() }
    }

    private func list(_ health: LibraryHealth, _ items: [HealthReportItem]) -> some View {
        List {
            ForEach(items) { item in
                HStack(spacing: 12) {
                    AsyncTileImage {
                        guard let id = item.assetId else { throw URLError(.fileDoesNotExist) }
                        return try await loader.image(for: id)
                    }
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.filename).lineLimit(1)
                        Text(item.isOriginal ? "Original" : "Thumbnail or converted video. Immich can make it again.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            if next != nil {
                Button("Show More") { Task { await loadMore() } }
            }
        }
        .overlay {
            if items.isEmpty { ContentUnavailableView("None", systemImage: "checkmark.circle") }
        }
        .safeAreaInset(edge: .top, spacing: 0) { header(health) }
    }

    private func header(_ health: LibraryHealth) -> some View {
        HStack(spacing: 12) {
            Picker("Show", selection: $kind) {
                Text("Missing (\(health.missing.formatted()))").tag(HealthReportItem.Kind.missing)
                Text("Changed (\(health.mismatched.formatted()))").tag(HealthReportItem.Kind.mismatched)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Text(kind == .missing
                 ? "The library lists these files, but they are not on the server's disk."
                 : "These files are not what was uploaded.")
                .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            Spacer()
            if isChecking { ProgressView().controlSize(.small) }
            Button("Check These Again") { Task { await recheck() } }
                .disabled(isChecking)
                .help("The server looks at the listed files again, and repaired ones leave the list. New problems are found by its nightly check.")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func load() async {
        guard let client = loader.client else { failure = "Connect to your server in Settings first."; return }
        items = nil
        failure = nil
        do {
            try await monitor.check()
            let page = try await client.healthReport(kind)
            (items, next) = (page.items, page.next)
            monitor.markSeen()
        } catch where Task.isCancelled {
        } catch { failure = error.localizedDescription }
    }

    private func loadMore() async {
        guard let client = loader.client, let cursor = next else { return }
        do {
            let page = try await client.healthReport(kind, after: cursor)
            items = (items ?? []) + page.items
            next = page.next
        } catch { failure = error.localizedDescription }
    }

    /// The server works in the background, so wait until the numbers stop moving.
    private func recheck() async {
        guard let client = loader.client else { return }
        isChecking = true
        defer { isChecking = false }
        do {
            try await client.recheckReportedFiles()
            var (last, unchanged) = (monitor.health, 0)
            for _ in 0..<60 where unchanged < 4 {
                try await Task.sleep(for: .seconds(3))
                try await monitor.check()
                unchanged = monitor.health == last ? unchanged + 1 : 0
                last = monitor.health
            }
            await load()
        } catch is CancellationError {
        } catch { failure = error.localizedDescription }
    }
}
