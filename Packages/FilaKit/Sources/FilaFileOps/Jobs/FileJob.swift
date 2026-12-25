import CRemoveFile
import Darwin
import FilaProtocol
import Foundation

public final class FileJob: @unchecked Sendable {
    private let request: JobRequest
    private let operations: FileOperations
    private let cancellation = NSLock()
    private var cancelled = false
    private var helper: pid_t = 0

    public internal(set) var skippedItems: Int64 = 0

    public init(request: JobRequest, operations: FileOperations) {
        self.request = request
        self.operations = operations
    }

    public func cancel() {
        // Signal under the same lock `detachHelper` takes before reaping so it cannot hit a recycled pid.
        cancellation.lock()
        cancelled = true
        let pid = helper
        if pid > 0 { kill(pid, SIGTERM) }
        cancellation.unlock()
        guard pid > 0 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.killHelper(pid)
        }
    }

    func attachHelper(_ pid: pid_t) {
        cancellation.lock()
        helper = pid
        let stop = cancelled
        cancellation.unlock()
        if stop { cancel() }
    }

    func detachHelper() {
        cancellation.lock()
        helper = 0
        cancellation.unlock()
    }

    private func killHelper(_ pid: pid_t) {
        cancellation.lock()
        if helper == pid { kill(pid, SIGKILL) }
        cancellation.unlock()
    }

    public var isCancelled: Bool {
        cancellation.lock()
        defer { cancellation.unlock() }
        return cancelled
    }

    public func run(
        report: @escaping (JobProgress) -> Void,
        matches: @escaping (SearchBatch) -> Void = { _ in },
        note: @escaping (String) -> Void = { _ in },
    ) -> FilaFailure {
        let tally = JobTally(job: self, report: report, note: note)
        do {
            if request.kind.isArchive { return try archive(report: report, note: note) }
            try perform(tally: tally, matches: matches)
            tally.flush()
            return FilaFailure(code: .success)
        } catch let failure as FilaFailure {
            return failure
        } catch {
            return FilaFailure(code: .operationFailed)
        }
    }

    // MARK: - The work

    private func archive(report: @escaping (JobProgress) -> Void, note: @escaping (String) -> Void) throws -> FilaFailure {
        guard let helper = operations.archiveHelper else { throw FilaFailure(code: .invalidRequest, systemError: ENOSYS) }
        guard request.archive != nil, request.destination != nil, !request.sources.isEmpty else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL)
        }
        for source in request.sources { _ = try FilaPath.canonical(source) }
        return try ArchiveHelperRun.run(
            helper: helper,
            task: ArchiveHelperTask(request: request, bootstrapRoot: operations.bootstrapRoot),
            job: self,
            report: report,
            note: note,
        )
    }

    private func perform(tally: JobTally, matches: @escaping (SearchBatch) -> Void) throws {
        // Resolve and guard every source before mutating anything.
        let sources = try request.sources.map { source -> String in
            switch request.kind {
            case .move, .delete, .restore:
                try operations.resolveForDestruction(source, overrideGuard: request.overrideGuard)
            case .copy, .search:
                try FilaPath.canonical(source)
            case .compress, .extract:
                preconditionFailure("archive jobs run in the helper")
            }
        }
        if request.kind == .search {
            return try search(sources, tally: tally, deliver: matches)
        }

        let sourceSet = Set(sources)
        guard sourceSet.count == sources.count else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, reason: .overlappingSources)
        }
        for source in sources {
            var parent = FilaPath.directory(of: source)
            while parent != source {
                guard !sourceSet.contains(parent) else {
                    throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: source, reason: .overlappingSources)
                }
                if parent == "/" { break }
                parent = FilaPath.directory(of: parent)
            }
        }

        var targets: [String] = []
        if request.kind == .restore {
            targets = try sources.map { try restoreTarget(for: $0) }
            guard Set(targets).count == targets.count else {
                throw FilaFailure(code: .invalidRequest, systemError: EINVAL, reason: .conflictingNames)
            }
        } else if request.kind != .delete {
            let directory = try destinationDirectory()
            targets = try sources.map { try target(in: directory, for: $0) }
            guard Set(targets).count == targets.count else {
                throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: directory, reason: .conflictingNames)
            }
        }

        // A merge must not write into any selected source, including when
        // the destination is an ancestor of it or belongs to another root.
        func validateCopyOverlap() throws {
            for target in targets {
                guard !sources.contains(where: {
                    $0 == target || FilaGuard.isAncestor(target, of: $0) || FilaGuard.isAncestor($0, of: target)
                }) else {
                    throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: target, reason: .overlappingSources)
                }
            }
        }
        if request.kind == .copy { try validateCopyOverlap() }

        var copyDirectory: Int32 = -1
        defer { if copyDirectory >= 0 { close(copyDirectory) } }
        // filad has a 6 MB jetsam limit. Keep compact identities, cap both
        // dictionary entries and retained UTF-8 keys, and refuse before writes
        // rather than silently dropping an approved directory's identity.
        var directorySnapshots: [String: (device: dev_t, inode: ino_t)] = [:]
        var snapshotPathBytes = 0
        func validateCopyDirectory() throws {
            try validateCopyOverlap()
            if let target = targets.first {
                try verifyDirectory(FilaPath.directory(of: target), descriptor: copyDirectory)
            }
        }
        func validateSnapshot(_ path: String, _ current: stat?) throws {
            guard let previous = directorySnapshots[path] else { return }
            guard let current, current.st_mode & S_IFMT == S_IFDIR,
                  current.st_dev == previous.device, current.st_ino == previous.inode else {
                throw FilaFailure(errno: EAGAIN, path: path)
            }
        }
        if request.kind == .copy, request.overwrite, let target = targets.first {
            // Pin before the first report, not after a callback may have
            // exchanged the chosen directory for a different real directory.
            copyDirectory = try filaOpenDirectory(FilaPath.directory(of: target))
            for (source, target) in zip(sources, targets) {
                try copyMerging(source, to: target, tally: nil, validateParents: validateCopyDirectory) { path, metadata in
                    guard let metadata, metadata.st_mode & S_IFMT == S_IFDIR else { return }
                    if directorySnapshots[path] != nil {
                        try validateSnapshot(path, metadata)
                        return
                    }
                    let bytes = path.utf8.count
                    guard directorySnapshots.count < 1024, bytes <= 128 * 1024 - snapshotPathBytes else {
                        throw FilaFailure(errno: ENOMEM, path: path)
                    }
                    directorySnapshots[path] = (metadata.st_dev, metadata.st_ino)
                    snapshotPathBytes += bytes
                }
            }
        }

        for (index, source) in sources.enumerated() {
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            tally.beginItem(source)
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            switch request.kind {
            case .copy:
                if request.overwrite {
                    try copyMerging(
                        source, to: targets[index], tally: tally,
                        validateParents: validateCopyDirectory, inspect: validateSnapshot,
                    )
                } else {
                    try copy(source, to: targets[index], overwrite: false, tally: tally)
                }
            case .move: try move(source, to: targets[index], overwrite: request.overwrite, tally: tally)
            case .restore:
                try move(source, to: targets[index], overwrite: false, tally: tally)
                clearTrashRecord(at: targets[index])
            case .delete: try delete(source, tally: tally)
            case .search, .compress, .extract: break
            }
        }
    }

    private func search(_ roots: [String], tally: JobTally, deliver: @escaping (SearchBatch) -> Void) throws {
        guard let query = request.query, !query.text.isEmpty else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL)
        }
        let search = TreeSearch(query: query, job: self, tally: tally, deliver: deliver)
        defer { search.flush() }
        for root in roots {
            if isCancelled { throw FilaFailure(code: .cancelled, path: root) }
            try search.run(root: root)
        }
    }

    private func destinationDirectory() throws -> String {
        guard let destination = request.destination else { throw FilaFailure(code: .invalidRequest) }
        let directory = try operations.resolveForWrite(FilaPath.resolve(FilaPath.canonical(destination)))
        var metadata = stat()
        try filaCheck(directory) { lstat(directory, &metadata) }
        guard metadata.st_mode & S_IFMT == S_IFDIR else {
            throw FilaFailure(code: .operationFailed, systemError: ENOTDIR, path: directory)
        }
        return directory
    }

    private func target(in directory: String, for source: String) throws -> String {
        guard source != directory, !FilaGuard.isAncestor(source, of: directory) else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: directory, reason: .insideSource)
        }

        let expected = FilaPath.join(directory, FilaPath.name(of: source))
        let target = try operations.resolveForWrite(expected)
        // Merge children already have canonical parents. Never approve a new
        // spelling reached through an ancestor swapped since the last check.
        guard request.kind != .copy || target == expected else {
            throw FilaFailure(errno: ELOOP, path: expected)
        }
        var sourceMetadata = stat()
        try filaCheck(source) { lstat(source, &sourceMetadata) }
        var targetMetadata = stat()
        guard lstat(target, &targetMetadata) == 0 else {
            guard Darwin.errno == ENOENT else { throw FilaFailure(errno: Darwin.errno, path: target) }
            return target
        }
        guard sourceMetadata.st_dev != targetMetadata.st_dev || sourceMetadata.st_ino != targetMetadata.st_ino else {
            throw FilaFailure(
                code: .invalidRequest,
                systemError: EINVAL,
                path: target,
                reason: source == target ? .sameLocation : .sameItem,
            )
        }
        // Check destruction guard before item-kind mismatch when overwrite is requested.
        if request.overwrite {
            _ = try operations.resolveForDestruction(target, overrideGuard: request.overrideGuard)
        }
        let sameKinds = request.kind == .copy
            ? sourceMetadata.st_mode & S_IFMT == targetMetadata.st_mode & S_IFMT
            : (sourceMetadata.st_mode & S_IFMT == S_IFDIR) == (targetMetadata.st_mode & S_IFMT == S_IFDIR)
        guard sameKinds else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: target, reason: .differentItemKinds)
        }
        guard request.overwrite else { throw FilaFailure(code: .operationFailed, systemError: EEXIST, path: target) }
        if request.kind != .copy, targetMetadata.st_mode & S_IFMT == S_IFDIR {
            guard let entries = opendir(target) else { throw FilaFailure(errno: Darwin.errno, path: target) }
            defer { closedir(entries) }
            Darwin.errno = 0
            while let entry = readdir(entries) {
                let name = filaText(entry.pointee.d_name)
                guard name == "." || name == ".." else {
                    throw FilaFailure(code: .operationFailed, systemError: ENOTEMPTY, path: target)
                }
            }
            guard Darwin.errno == 0 else { throw FilaFailure(errno: Darwin.errno, path: target) }
        }
        return target
    }

    /// Only existing directory intersections are enumerated here. Each new
    /// subtree or leaf still goes through the metadata-preserving bulk copy.
    /// A nil tally inspects all discoverable conflicts before the batch writes.
    private func copyMerging(
        _ source: String,
        to destination: String,
        tally: JobTally?,
        validateParents: () throws -> Void = {},
        inspect: (String, stat?) throws -> Void = { _, _ in },
    ) throws {
        if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
        try validateParents()
        let sourceParent = FilaPath.directory(of: source)
        let destinationParent = FilaPath.directory(of: destination)
        let from = try filaOpenDirectory(sourceParent)
        defer { close(from) }
        let into = try filaOpenDirectory(destinationParent)
        defer { close(into) }

        func validate() throws {
            try validateParents()
            try verifyDirectory(sourceParent, descriptor: from)
            try verifyDirectory(destinationParent, descriptor: into)
            guard try target(in: destinationParent, for: source) == destination else {
                throw FilaFailure(errno: ELOOP, path: destination)
            }
            try verifyDirectory(sourceParent, descriptor: from)
            try verifyDirectory(destinationParent, descriptor: into)
        }
        try validate()
        var original = stat(), existing = stat()
        try filaCheck(source) { fstatat(from, FilaPath.name(of: source), &original, AT_SYMLINK_NOFOLLOW) }
        let occupied = fstatat(into, FilaPath.name(of: destination), &existing, AT_SYMLINK_NOFOLLOW) == 0
        if !occupied, Darwin.errno != ENOENT { throw FilaFailure(errno: Darwin.errno, path: destination) }
        try inspect(source, original)
        try inspect(destination, occupied ? existing : nil)
        guard occupied, original.st_mode & S_IFMT == S_IFDIR, existing.st_mode & S_IFMT == S_IFDIR else {
            guard let tally else { return }
            tally.beginItem(source)
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            try validate()
            func validateItem() throws {
                try validate()
                var current = stat()
                try filaCheck(source) { fstatat(from, FilaPath.name(of: source), &current, AT_SYMLINK_NOFOLLOW) }
                guard current.st_dev == original.st_dev, current.st_ino == original.st_ino,
                      current.st_mode & S_IFMT == original.st_mode & S_IFMT else {
                    throw FilaFailure(errno: EAGAIN, path: source)
                }
                if original.st_mode & S_IFMT == S_IFDIR {
                    var appeared = stat()
                    if fstatat(into, FilaPath.name(of: destination), &appeared, AT_SYMLINK_NOFOLLOW) == 0 {
                        // A directory appearing after the merge decision must
                        // not be replaced wholesale, even when it is empty.
                        throw FilaFailure(errno: EAGAIN, path: destination)
                    }
                    guard Darwin.errno == ENOENT else { throw FilaFailure(errno: Darwin.errno, path: destination) }
                }
            }
            try copy(
                source, to: destination, overwrite: true, tally: tally,
                destinationDescriptor: into, validatePublication: validateItem,
            )
            return
        }

        let sourceDirectory = try filaOpenDirectory(source)
        // fdopendir takes ownership only on success.
        guard let entries = fdopendir(sourceDirectory) else {
            let code = Darwin.errno
            close(sourceDirectory)
            throw FilaFailure(errno: code, path: source)
        }
        defer { closedir(entries) }
        let destinationDirectory = try filaOpenDirectory(destination)
        defer { close(destinationDirectory) }
        var openedSource = stat(), openedDestination = stat()
        try filaCheck(source) { fstat(sourceDirectory, &openedSource) }
        try filaCheck(destination) { fstat(destinationDirectory, &openedDestination) }
        guard openedSource.st_dev == original.st_dev, openedSource.st_ino == original.st_ino,
              openedDestination.st_dev == existing.st_dev, openedDestination.st_ino == existing.st_ino else {
            throw FilaFailure(errno: EAGAIN, path: destination)
        }
        func validateDirectories() throws {
            try validate()
            try verifyDirectory(source, descriptor: sourceDirectory)
            try verifyDirectory(destination, descriptor: destinationDirectory)
        }
        while true {
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            Darwin.errno = 0
            guard let entry = readdir(entries) else {
                guard Darwin.errno == 0 else { throw FilaFailure(errno: Darwin.errno, path: source) }
                break
            }
            let name = filaText(entry.pointee.d_name)
            if name == "." || name == ".." { continue }
            try validateDirectories()
            try copyMerging(
                FilaPath.join(source, name),
                to: FilaPath.join(destination, name),
                tally: tally,
                validateParents: validateDirectories,
                inspect: inspect,
            )
        }
    }

    /// Reopening refuses links in any ancestor; identity also catches a real
    /// directory exchanged for another after a progress callback.
    private func verifyDirectory(_ path: String, descriptor: Int32) throws {
        let current = try filaOpenDirectory(path)
        defer { close(current) }
        var pinned = stat(), now = stat()
        try filaCheck(path) { fstat(descriptor, &pinned) }
        try filaCheck(path) { fstat(current, &now) }
        guard pinned.st_dev == now.st_dev, pinned.st_ino == now.st_ino else {
            throw FilaFailure(errno: EAGAIN, path: path)
        }
    }

    private func copy(
        _ source: String,
        to target: String,
        overwrite: Bool,
        tally: JobTally,
        destinationDescriptor: Int32? = nil,
        validatePublication: () throws -> Void = {},
        prepare: (String) throws -> Void = { _ in },
    ) throws {
        let (directory, targetName) = filaSplit(target)
        let temporaryName = ".fila-copy-\(UUID().uuidString)"
        let temporary = try operations.resolveForWrite(FilaPath.join(directory, temporaryName))
        let ownedDescriptor: Int32? = try destinationDescriptor == nil ? filaOpenDirectory(directory) : nil
        let into = destinationDescriptor ?? ownedDescriptor!
        defer { if let ownedDescriptor { close(ownedDescriptor) } }
        func discard() throws {
            guard destinationDescriptor != nil else {
                return try operations.discardTemporary(temporary)
            }
            // A merge parent can have moved during a copyfile callback. Find
            // our temporary through the held descriptor, not a replacement link.
            var info = stat()
            guard fstatat(into, temporaryName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                guard Darwin.errno == ENOENT else { throw FilaFailure(errno: Darwin.errno, path: target) }
                return
            }
            if info.st_mode & S_IFMT != S_IFDIR {
                if info.st_nlink == 1, info.st_flags != 0 {
                    try filaSetFlags(0, of: temporaryName, in: into, path: target)
                }
                try filaCheck(target) { unlinkat(into, temporaryName, 0) }
                return
            }
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            try filaCheck(target) { fcntl(into, F_GETPATH, &buffer) }
            let current = String(cString: buffer)
            try verifyDirectory(current, descriptor: into)
            try operations.discardTemporary(FilaPath.join(current, temporaryName))
        }
        var phase = "validate-publication"
        do {
            try validatePublication()
            // Whole-folder clonefile drops inner ACLs and setuid bits, so folders use per-item copyfile(COPYFILE_CLONE).
            func cloneWhole() -> Bool {
                if clonefileat(AT_FDCWD, source, into, temporaryName, UInt32(CLONE_NOFOLLOW | CLONE_ACL)) == 0 { return true }
                return Darwin.errno == EINVAL
                    && clonefileat(AT_FDCWD, source, into, temporaryName, UInt32(CLONE_NOFOLLOW)) == 0
            }
            var sourceMetadata = stat()
            let sourceKnown = lstat(source, &sourceMetadata) == 0
            let isFolder = sourceKnown && sourceMetadata.st_mode & S_IFMT == S_IFDIR
            phase = "clone"
            var cloned = !isFolder && cloneWhole()
            let cloneErrno = !isFolder && !cloned ? Darwin.errno : 0
            if cloned, sourceKnown {
                phase = "restore-setid"
                try filaRestoreSetID(of: temporaryName, in: into, path: temporary, source: sourceMetadata)
            }
            if !cloned {
                phase = "copyfile clone_errno=\(cloneErrno)"
                do {
                    try copyTree(source, to: temporary, tally: tally)
                } catch let failure as FilaFailure where isFolder && failure.systemError == ENOTSUP {
                    // Fallback for folders holding pipes/sockets/devices that copyfile cannot copy.
                    if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
                    try discard()
                    cloned = cloneWhole()
                    guard cloned else { throw failure }
                    tally.forgetFailure()
                }
            }
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            var metadata = stat()
            phase = "temporary-metadata"
            try filaCheck(temporary) { fstatat(into, temporaryName, &metadata, AT_SYMLINK_NOFOLLOW) }
            let immovable = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)
            if metadata.st_flags & immovable != 0 {
                try operations.requireUnshared(metadata, path: temporary)
                try filaSetFlags(metadata.st_flags & ~immovable, of: temporaryName, in: into, path: temporary)
            }
            phase = "prepare"
            try prepare(temporary)
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            phase = "validate-publication"
            try validatePublication()
            phase = "publish-rename"
            try filaCheck(target) {
                renameatx_np(into, temporaryName, into, targetName, overwrite ? 0 : UInt32(RENAME_EXCL))
            }
            if metadata.st_flags & immovable != 0 {
                phase = "restore-published-flags"
                try filaSetFlags(metadata.st_flags, of: targetName, in: into, path: target)
            }
            if cloned { tally.finishedItem() }
        } catch var failure as FilaFailure {
            if request.kind == .copy, failure.code != .cancelled, tally.failure == nil {
                tally.noteCopyFailure(source: source, destination: target, code: failure.systemError, phase: phase)
            }
            try discard()
            if let path = failure.path { failure.path = filaReplacingPrefix(temporary, with: target, in: path) }
            throw failure
        } catch {
            try discard()
            throw error
        }
    }

    private func move(_ source: String, to target: String, overwrite: Bool, tally: JobTally) throws {
        let failure = try filaRename(source, to: target, flags: overwrite ? 0 : UInt32(RENAME_EXCL))
        if failure == 0 {
            tally.finishedItem()
            return
        }
        guard failure == EXDEV else { throw FilaFailure(errno: failure, path: target) }
        try copy(source, to: target, overwrite: overwrite, tally: tally)
        if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
        try removeTree(source, tally: tally)
    }

    private func delete(_ source: String, tally: JobTally) throws {
        guard request.useTrash else { return try removeTree(source, tally: tally) }
        try moveIntoTrash(source, at: trashDirectory(for: source), tally: tally)
    }

    // MARK: - libSystem

    private func copyTree(_ source: String, to target: String, tally: JobTally) throws {
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(filaCopyProgress, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(tally).toOpaque())
        var from = stat()
        var onto = stat()
        tally.clonesInPlace = lstat(source, &from) == 0 && stat(FilaPath.directory(of: target), &onto) == 0
            && from.st_dev == onto.st_dev
        defer { tally.clonesInPlace = false }

        let flags = COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_EXCL | COPYFILE_DATA_SPARSE
            | COPYFILE_CLONE
        let result = copyfile(source, target, state, copyfile_flags_t(flags))
        let copyErrno = Darwin.errno
        if let failure = tally.failure { throw failure }
        guard result == 0 else {
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            let code = copyErrno
            throw FilaFailure(errno: code, path: filaCopyFailurePath(code, source: source, destination: target))
        }
    }

    private func removeTree(_ source: String, tally: JobTally) throws {
        let state = removefile_state_alloc()
        defer { removefile_state_free(state) }
        removefile_state_set(
            state,
            UInt32(REMOVEFILE_STATE_CONFIRM_CALLBACK),
            unsafeBitCast(filaRemoveProgress, to: UnsafeRawPointer.self),
        )
        removefile_state_set(state, UInt32(REMOVEFILE_STATE_CONFIRM_CONTEXT), Unmanaged.passUnretained(tally).toOpaque())
        try DeletionQuarantine.remove(source, operations: operations, isCancelled: { self.isCancelled }) { staged in
            tally.removalPath = (staged, source)
            defer { tally.removalPath = nil }
            let result = removefile(staged, state, removefile_flags_t(REMOVEFILE_RECURSIVE))
            let code = Darwin.errno
            if result != 0 {
                if code == ECANCELED, isCancelled { throw FilaFailure(code: .cancelled, path: source) }
                throw FilaFailure(errno: code, path: source)
            }
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
        }
    }

    // MARK: - Trash

    private func trashDirectory(for path: String) throws -> String {
        // `statfs` on parent, not item, because `statfs` follows symlinks (dangling links would fail ENOENT).
        var volume = statfs()
        let container = FilaPath.directory(of: path)
        guard statfs(container, &volume) == 0 else { throw FilaFailure(errno: Darwin.errno, path: container) }
        let base = try operations.trashBase(volumeMountPoint: filaText(volume.f_mntonname))
        let trash = try operations.resolveForWrite(FilaTrash.directory(under: base))
        if mkdir(trash, 0o700) != 0 {
            guard Darwin.errno == EEXIST else { throw FilaFailure(errno: Darwin.errno, path: trash) }
        }
        var metadata = stat()
        try filaCheck(trash) { lstat(trash, &metadata) }
        guard metadata.st_mode & S_IFMT == S_IFDIR else { throw FilaFailure(errno: ENOTDIR, path: trash) }
        return trash
    }

    private func moveIntoTrash(_ source: String, at directory: String, tally: JobTally) throws {
        guard source != directory, !FilaGuard.isAncestor(source, of: directory) else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: source)
        }
        let name = FilaPath.name(of: source)
        let from = try filaOpenDirectory(FilaPath.directory(of: source))
        defer { close(from) }
        let into = try filaOpenDirectory(directory)
        defer { close(into) }
        for suffix in 0 ..< 1000 {
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            let trashName = FilaTrash.itemName(name, suffix: suffix)
            let candidate = try operations.resolveForWrite(FilaPath.join(directory, trashName))
            if renameatx_np(from, name, into, trashName, UInt32(RENAME_EXCL)) == 0 {
                try? recordOrigin(source, on: candidate, keepingExisting: FilaPath.directory(of: source) == directory)
                tally.finishedItem()
                return
            }
            let failure = Darwin.errno
            if failure == EEXIST { continue }
            guard failure == EXDEV else { throw FilaFailure(errno: failure, path: candidate) }
            var existing = stat()
            if fstatat(into, trashName, &existing, AT_SYMLINK_NOFOLLOW) == 0 { continue }
            guard Darwin.errno == ENOENT else { throw FilaFailure(errno: Darwin.errno, path: candidate) }
            do {
                try copy(source, to: candidate, overwrite: false, tally: tally) { temporary in
                    try self.recordOrigin(source, on: temporary, keepingExisting: false)
                }
            } catch let error as FilaFailure where error.systemError == EEXIST {
                continue
            }
            if isCancelled { throw FilaFailure(code: .cancelled, path: source) }
            try removeTree(source, tally: tally)
            return
        }
        throw FilaFailure(code: .operationFailed, systemError: EEXIST, path: FilaPath.join(directory, name))
    }

    private func recordOrigin(_ source: String, on trashed: String, keepingExisting: Bool) throws {
        var metadata = stat()
        try filaCheck(trashed) { lstat(trashed, &metadata) }
        guard metadata.st_mode & S_IFMT == S_IFDIR || metadata.st_nlink == 1 else {
            throw FilaFailure(errno: EMLINK, path: trashed)
        }
        if keepingExisting { return }
        try operations.setAttributes(AttributeChange(extendedAttribute: (FilaTrash.originAttribute, Data(source.utf8))), at: trashed)
        if let identity = request.trashID {
            try operations.setAttributes(
                AttributeChange(extendedAttribute: (FilaTrash.jobAttribute, Data(identity.uuidString.utf8))),
                at: trashed,
            )
        } else {
            _ = try? operations.setAttributes(AttributeChange(extendedAttribute: (FilaTrash.jobAttribute, nil)), at: trashed)
        }
    }

    private func restoreTarget(for source: String) throws -> String {
        var volume = statfs()
        let parent = FilaPath.directory(of: source)
        try filaCheck(parent) { statfs(parent, &volume) }
        let base = try operations.trashBase(volumeMountPoint: filaText(volume.f_mntonname))
        let directory = try operations.resolveForWrite(FilaTrash.directory(under: base))
        guard parent == directory else { throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: source) }
        if let identity = request.trashID {
            let recorded = try operations.extendedAttribute(FilaTrash.jobAttribute, at: source)
            guard recorded == Data(identity.uuidString.utf8) else { throw FilaFailure(code: .notFound, path: source) }
        }
        let data = try operations.extendedAttribute(FilaTrash.originAttribute, at: source)
        guard let origin = String(data: data, encoding: .utf8), origin.utf8.first == UInt8(ascii: "/") else {
            throw FilaFailure(errno: ENOATTR, path: source)
        }
        let target = try operations.resolveForWrite(origin)
        guard target != directory, !FilaGuard.isAncestor(directory, of: target), !FilaGuard.isAncestor(source, of: target) else {
            throw FilaFailure(code: .invalidRequest, systemError: EINVAL, path: target)
        }
        var metadata = stat()
        if lstat(target, &metadata) == 0 { throw FilaFailure(errno: EEXIST, path: target) }
        guard Darwin.errno == ENOENT else { throw FilaFailure(errno: Darwin.errno, path: target) }
        return target
    }

    private func clearTrashRecord(at path: String) {
        for name in [FilaTrash.originAttribute, FilaTrash.jobAttribute] {
            _ = try? operations.setAttributes(AttributeChange(extendedAttribute: (name, nil)), at: path)
        }
    }
}

func filaReplacingPrefix(_ prefix: String, with replacement: String, in path: String) -> String {
    if path == prefix { return replacement }
    let head = Array((prefix + "/").utf8)
    let bytes = Array(path.utf8)
    guard bytes.starts(with: head) else { return path }
    return replacement + "/" + String(decoding: bytes[head.count...], as: UTF8.self)
}

func filaSameVolume(_ first: String, _ second: String) -> Bool {
    var one = stat()
    var other = stat()
    guard lstat(first, &one) == 0, lstat(second, &other) == 0 else { return false }
    return one.st_dev == other.st_dev
}
