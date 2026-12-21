import FilaLog
import FilaProtocol
import Foundation

struct FileSearchResult: Hashable {
    var directory: String
    var node: FileNode

    var path: String { directory == "/" ? "/" + node.name : directory + "/" + node.name }
}

enum FileSearch {
    static let resultLimit = 10000

    struct Summary {
        var unreadableDirectories = 0
        var skippedLinks = 0
        var isTruncated = false
        var wasCancelled = false
    }

    @MainActor
    @discardableResult
    static func run(
        root: String,
        needle: String,
        session: FileSession,
        limit: Int = resultLimit,
        onSummary: (@MainActor (Summary) -> Void)? = nil,
        onVisit: @MainActor (String) -> Void,
        onHit: @MainActor (FileSearchResult) async -> Void,
    ) async -> Int {
        var summary = Summary()
        defer {
            summary.wasCancelled = summary.wasCancelled || Task.isCancelled
            onSummary?(summary)
        }
        let needle = needle.lowercased()
        guard !needle.isEmpty, limit > 0 else { return 0 }
        FilaLog.info("search \"\(needle)\" under \(root)")
        let startedAt = Date()
        var frontier = [root]
        var next = 0
        var found = 0
        defer {
            FilaLog.info(
                "search \"\(needle)\" ended: \(found) hit(s), \(summary.skippedLinks) link(s) not entered,"
                    + " \(summary.unreadableDirectories) unreadable folder(s)"
                    + (summary.isTruncated ? ", truncated" : "")
                    + (Task.isCancelled ? ", cancelled" : "")
                    + ", \(Int(Date().timeIntervalSince(startedAt) * 1000))ms",
            )
        }
        while next < frontier.count, found < limit {
            let directory = frontier[next]
            frontier[next] = ""
            next += 1
            guard !Task.isCancelled else { return summary.skippedLinks }
            onVisit(directory)
            var seen: Set<String> = []
            do {
                for try await page in DirectoryReader.pages(in: directory, session: session) {
                    for node in page where seen.insert(node.name).inserted {
                        guard !Task.isCancelled else { return summary.skippedLinks }
                        let hit = FileSearchResult(directory: directory, node: node)
                        if node.kind == .symbolicLink {
                            summary.skippedLinks += 1
                        }
                        if node.name.lowercased().contains(needle) {
                            await onHit(hit)
                            found += 1
                            if found >= limit {
                                summary.isTruncated = true
                                return summary.skippedLinks
                            }
                        }
                        if node.kind == .directory {
                            frontier.append(hit.path)
                        }
                    }
                    onSummary?(summary)
                }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else {
                    summary.wasCancelled = true
                    return summary.skippedLinks
                }
                summary.unreadableDirectories += 1
                onSummary?(summary)
                continue
            }
        }
        return summary.skippedLinks
    }
}

/// Only a result refresh hint; destructive paths are still validated by the backend.
struct FileSearchChanges {
    private var paths: Set<String> = []
    private(set) var revision = 0

    mutating func record(_ paths: [String]) {
        self.paths.formUnion(paths)
        revision += 1
    }

    func contains(_ path: String) -> Bool {
        var candidate = path
        while !candidate.isEmpty {
            if paths.contains(candidate) { return true }
            let parent = (candidate as NSString).deletingLastPathComponent
            if parent == candidate { break }
            candidate = parent
        }
        return false
    }
}
