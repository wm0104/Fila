import CRemoveFile
import Darwin
import Dispatch
import FilaProtocol
import Foundation

final class JobTally {
    let job: FileJob
    private(set) var failure: FilaFailure?
    var clonesInPlace = false
    /// A delete's private location is not the path the user selected.
    var removalPath: (staged: String, original: String)?

    private let report: (JobProgress) -> Void
    private let note: (String) -> Void
    private var completedBytes: Int64 = 0
    private var currentFileBytes: Int64 = 0
    private var itemsDone: Int64 = 0
    private var currentPath = ""
    private var lastReport = DispatchTime(uptimeNanoseconds: 1)

    init(job: FileJob, report: @escaping (JobProgress) -> Void, note: @escaping (String) -> Void = { _ in }) {
        self.job = job
        self.report = report
        self.note = note
    }

    func beginItem(_ path: String) {
        currentPath = path
        currentFileBytes = 0
        emit(throttled: true)
    }

    func fileProgress(_ bytes: Int64) {
        currentFileBytes = bytes
        emit(throttled: true)
    }

    func finishedItem() {
        completedBytes += currentFileBytes
        currentFileBytes = 0
        itemsDone += 1
        emit(throttled: true)
    }

    func flush() { emit(throttled: false) }

    func recordCopyFailure(source: String?, destination: String?, code: Int32? = nil, phase: String = "copyfile") {
        let saved = Darwin.errno
        defer { Darwin.errno = saved }
        guard failure == nil else { return }
        let captured = code ?? saved
        let error = captured == 0 ? EIO : captured
        failure = FilaFailure(errno: error, path: filaCopyFailurePath(error, source: source, destination: destination))
        noteCopyFailure(source: source, destination: destination, code: error, phase: phase)
    }

    /// Diagnostics never decide whether a copy continues or which error wins.
    func noteCopyFailure(source: String?, destination: String?, code: Int32, phase: String) {
        let saved = Darwin.errno
        defer { Darwin.errno = saved }
        func display(_ path: String?) -> String {
            String((path ?? "-").unicodeScalars.prefix(1024).map { scalar in
                CharacterSet.controlCharacters.contains(scalar) ? "\u{FFFD}" : String(scalar)
            }.joined())
        }
        note("copy failure phase=\(phase) errno=\(code) uid=\(getuid()) euid=\(geteuid()) gid=\(getgid()) egid=\(getegid()) source=\(display(source)) destination=\(display(destination))")
    }

    func recordFailure(_ failure: FilaFailure) {
        if self.failure == nil { self.failure = failure }
    }

    func forgetFailure() { failure = nil }

    private func emit(throttled: Bool) {
        let now = DispatchTime.now()
        if throttled, now.uptimeNanoseconds &- lastReport.uptimeNanoseconds < 100_000_000 { return }
        lastReport = now
        report(JobProgress(
            bytesDone: completedBytes + currentFileBytes,
            bytesTotal: 0,
            itemsDone: itemsDone,
            itemsTotal: 0,
            currentPath: currentPath,
        ))
    }
}

func filaFailsWriting(_ code: Int32) -> Bool {
    code == EROFS || code == ENOSPC || code == EDQUOT
}

func filaCopyFailurePath(_ code: Int32, source: String?, destination: String?) -> String? {
    if filaFailsWriting(code) { return destination ?? source }
    if (code == EPERM || code == EACCES), let destination, let source, access(source, R_OK) == 0 {
        return destination
    }
    return source
}

let filaCopyProgress: copyfile_callback_t = { what, stage, state, source, destination, context in
    let callbackErrno = Darwin.errno
    guard let context else { return COPYFILE_CONTINUE }
    let tally = Unmanaged<JobTally>.fromOpaque(context).takeUnretainedValue()
    if tally.job.isCancelled { return COPYFILE_QUIT }

    // Abort on errors so a partial copy is never reported as success.
    if stage == COPYFILE_ERR || what == COPYFILE_RECURSE_ERROR {
        var sourceFD: Int32 = -1
        var destinationFD: Int32 = -1
        if let state {
            _ = copyfile_state_get(state, UInt32(COPYFILE_STATE_SRC_FD), &sourceFD)
            _ = copyfile_state_get(state, UInt32(COPYFILE_STATE_DST_FD), &destinationFD)
        }
        tally.recordCopyFailure(
            source: source.map { String(cString: $0) },
            destination: destination.map { String(cString: $0) },
            code: callbackErrno,
            phase: "callback what=\(what) stage=\(stage) sourceFD=\(sourceFD) destinationFD=\(destinationFD)",
        )
        Darwin.errno = callbackErrno
        return COPYFILE_QUIT
    }

    if stage == COPYFILE_START || stage == COPYFILE_PROGRESS {
        do {
            var descriptor: Int32 = -1
            if what == COPYFILE_COPY_DATA,
               copyfile_state_get(state, UInt32(COPYFILE_STATE_DST_FD), &descriptor) == 0, descriptor >= 0
            {
                try StorageSpace.requireAvailable(descriptor: descriptor)
            } else if !tally.clonesInPlace, let destination {
                try StorageSpace.requireAvailable(at: FilaPath.directory(of: String(cString: destination)))
            }
        } catch let failure as FilaFailure {
            tally.recordFailure(failure)
            return COPYFILE_QUIT
        } catch {
            tally.recordFailure(FilaFailure(errno: EIO))
            return COPYFILE_QUIT
        }
    }

    switch (what, stage) {
    case (COPYFILE_RECURSE_FILE, COPYFILE_START), (COPYFILE_RECURSE_DIR, COPYFILE_START):
        tally.beginItem(source.map { String(cString: $0) } ?? "")
    case (COPYFILE_COPY_DATA, COPYFILE_PROGRESS), (COPYFILE_COPY_DATA, COPYFILE_FINISH):
        var copied: off_t = 0
        if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
            tally.fileProgress(Int64(copied))
        }
    case (COPYFILE_RECURSE_FILE, COPYFILE_FINISH), (COPYFILE_RECURSE_DIR, COPYFILE_FINISH):
        if what == COPYFILE_RECURSE_FILE, let source, let destination {
            do {
                try filaRestoreSetID(state: state, source: String(cString: source), clone: String(cString: destination))
            } catch let failure as FilaFailure {
                tally.recordFailure(failure)
                return COPYFILE_QUIT
            } catch {
                tally.recordFailure(FilaFailure(errno: EIO))
                return COPYFILE_QUIT
            }
        }
        tally.finishedItem()
    default:
        break
    }
    return COPYFILE_CONTINUE
}

private func filaRestoreSetID(state: copyfile_state_t?, source: String, clone: String) throws {
    var wasCloned = false
    guard copyfile_state_get(state, UInt32(COPYFILE_STATE_WAS_CLONED), &wasCloned) == 0, wasCloned else { return }
    var original = stat()
    guard lstat(source, &original) == 0 else { return }
    try filaWithDirectory(FilaPath.directory(of: clone)) { directory in
        try filaRestoreSetID(of: FilaPath.name(of: clone), in: directory, path: clone, source: original)
    }
}

/// Restores setuid/setgid cleared by `clonefile(2)` only if the cloned file still matches its source.
func filaRestoreSetID(of name: String, in directory: Int32, path: String, source: stat) throws {
    let setID = mode_t(S_ISUID | S_ISGID)
    guard source.st_mode & S_IFMT == S_IFREG, source.st_mode & setID != 0 else { return }
    var copied = stat()
    try filaCheck(path) { fstatat(directory, name, &copied, AT_SYMLINK_NOFOLLOW) }
    guard copied.st_mode & S_IFMT == S_IFREG, copied.st_nlink == 1,
          copied.st_uid == source.st_uid, copied.st_gid == source.st_gid,
          copied.st_size == source.st_size,
          copied.st_mtimespec.tv_sec == source.st_mtimespec.tv_sec,
          copied.st_mtimespec.tv_nsec == source.st_mtimespec.tv_nsec,
          copied.st_mode & 0o1777 == source.st_mode & 0o1777,
          copied.st_mode & setID != source.st_mode & setID
    else { return }
    let immovable = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)
    let flags = copied.st_flags
    if flags & immovable != 0 {
        do {
            try filaSetFlags(flags & ~immovable, of: name, in: directory, path: path)
        } catch let failure as FilaFailure where failure.systemError == EPERM {
            return
        }
    }
    try filaCheck(path) {
        fchmodat(directory, name, (copied.st_mode & 0o7777) | (source.st_mode & setID), AT_SYMLINK_NOFOLLOW)
    }
    if flags & immovable != 0 {
        try filaSetFlags(flags, of: name, in: directory, path: path)
    }
}

let filaRemoveProgress: removefile_callback_t = { _, path, context in
    guard let context else { return Int32(REMOVEFILE_PROCEED) }
    let tally = Unmanaged<JobTally>.fromOpaque(context).takeUnretainedValue()
    if tally.job.isCancelled { return Int32(REMOVEFILE_STOP) }
    let actual = path.map { String(cString: $0) } ?? ""
    let displayed = tally.removalPath.map { filaReplacingPrefix($0.staged, with: $0.original, in: actual) } ?? actual
    tally.beginItem(displayed)
    tally.finishedItem()
    return Int32(REMOVEFILE_PROCEED)
}
