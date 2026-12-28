import FilaClient
import FilaLog
import FilaProtocol
import Foundation
import UIKit

enum AtomicSave {
    @discardableResult
    static func write(_ data: Data, to path: String, link: any LocalFileAccess) async throws -> FileIdentity {
        let directory = (path as NSString).deletingLastPathComponent
        let temporary = (directory as NSString).appendingPathComponent(".fila-tmp-\(UUID().uuidString)")
        // O_CREAT | O_EXCL prevents symlink races on the staging path.
        let file = try await DescriptorFile.open(temporary, flags: O_CREAT | O_EXCL | O_WRONLY, mode: 0o600, link: link)
        let written: FileIdentity
        do {
            try file.write(data)
            written = try file.currentIdentity()
            file.close()
        } catch {
            file.close()
            await FileSession.shared.discardTemporary(temporary)
            throw error
        }
        do {
            try await link.replaceItem(at: path, withTemporary: temporary)
        } catch {
            await FileSession.shared.discardTemporary(temporary)
            throw error
        }
        FilaLog.info("saved \(data.count) bytes to \(path)")
        return written
    }

    static func target(of path: String, link: any LocalFileAccess) async throws -> FileDetails {
        var details = try await link.details(of: path)
        var hops = 0
        while details.node.kind == .symbolicLink {
            guard hops < 32, let target = details.node.link?.target, !target.isEmpty else {
                throw FilaFailure(errno: ELOOP, path: path)
            }
            hops += 1
            let folder = (details.path as NSString).deletingLastPathComponent
            details = try await link.details(of: target.hasPrefix("/") ? target : (folder as NSString).appendingPathComponent(target))
        }
        return details
    }

    @MainActor
    static func save(
        _ data: Data,
        to path: String,
        expecting loaded: FileIdentity?,
        link: any LocalFileAccess,
        from presenter: UIViewController,
    ) async throws -> Outcome {
        try await AtomicSaveOperation.run(path: path, expecting: loaded) { path in
            let target = try await Self.target(of: path, link: link)
            return .init(path: target.path, identity: FileIdentity(target.node))
        } confirm: {
            await confirmReplacement(from: presenter)
        } publish: { path in
            try await write(data, to: path, link: link)
        }
    }

    @MainActor
    static func confirmReplacement(from presenter: UIViewController) async -> Bool {
        await CardQuestion.ask(whenGone: false, from: presenter) { reply in
            let alert = UIAlertController(
                title: String(localized: "File Changed on Disk"),
                message: String(localized: "This file was changed after you opened it. Saving replaces those changes with yours."),
                preferredStyle: .alert,
            )
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in reply(false) })
            alert.addAction(UIAlertAction(title: String(localized: "Replace"), style: .destructive) { _ in reply(true) })
            return alert
        }
    }

    typealias Outcome = AtomicSaveOperation.Outcome
}

extension FileIdentity {
    init(_ status: stat) {
        self.init(
            inode: UInt64(status.st_ino),
            size: Int64(status.st_size),
            modified: Double(status.st_mtimespec.tv_sec) + Double(status.st_mtimespec.tv_nsec) / 1_000_000_000,
        )
    }

    init(_ node: FileNode) {
        self.init(inode: node.inode, size: node.size, modified: node.modified)
    }
}
