// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum DocumentImportKind: String, Sendable {
    case iso, firmware, machine, disk, pairing, drivers
}

struct ImportEntry: Identifiable, Sendable {
    let url: URL
    let kind: DocumentImportKind
    var id: URL { url }
}

enum ImportInbox {
    static func scan(_ directory: URL) throws -> [ImportEntry] {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                               options: [.skipsHiddenFiles])
        return files.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true else { return nil }
            let kind: DocumentImportKind?
            if values.isDirectory == true {
                let names = Set(((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).map { $0.lowercased() })
                if names.isSuperset(of: ["netkvm.inf", "netkvm.cat", "netkvm.sys"]) {
                    kind = .drivers
                } else if names.contains(VMRepository.rawDisk) || names.contains(VMRepository.packedDisk) {
                    kind = .machine
                } else {
                    kind = nil
                }
            } else if values.isRegularFile == true {
                kind = switch url.pathExtension.lowercased() {
                case "iso": .iso
                case "fd": .firmware
                case "img", "raw", "hvsparse": .disk
                case "mobiledevicepairing", "pairing", "plist": .pairing
                default: nil
                }
            } else {
                kind = nil
            }
            return kind.map { ImportEntry(url: url, kind: $0) }
        }.sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
    }
}

struct ImportProgress: Sendable {
    let label: String
    let bytes: UInt64
    let total: UInt64
}

enum ImportCopy {
    static let bufferSize = 4 << 20

    static func file(_ source: URL, to destination: URL,
                     progress: (@Sendable (UInt64, UInt64) -> Void)? = nil) throws {
        var inputFD = source.path.withCString { importOpen($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW, 0) }
        guard inputFD >= 0 else { throw fileError(errno, operation: "read", source: true) }
        defer { if inputFD >= 0 { _ = importClose(inputFD) } }

        var sourceInfo = stat()
        guard importFstat(inputFD, &sourceInfo) == 0 else {
            throw fileError(errno, operation: "read", source: true)
        }
        guard sourceInfo.st_size >= 0, (sourceInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw VMError.message("The selected import must be a regular file.")
        }
        let total = UInt64(sourceInfo.st_size)

        let fm = FileManager.default
        var outputFD = destination.path.withCString {
            importOpen($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        }
        guard outputFD >= 0 else {
            let code = errno
            if code == EEXIST {
                throw VMError.message("The destination already exists. The existing file was left unchanged.")
            }
            throw fileError(code, operation: "write", source: false)
        }
        var complete = false
        defer {
            if outputFD >= 0 { _ = importClose(outputFD) }
            if !complete { try? fm.removeItem(at: destination) }
        }

        var copied: UInt64 = 0
        var lastUpdate = Date.distantPast
        progress?(0, total)
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while copied < total {
            try Task.checkCancellation()
            let requested = Int(min(UInt64(buffer.count), total - copied))
            let bytesRead = buffer.withUnsafeMutableBytes { bytes in
                importRead(inputFD, bytes.baseAddress, requested)
            }
            if bytesRead < 0 {
                let code = errno
                if code == EINTR { continue }
                throw fileError(code, operation: "read", source: true)
            }
            guard bytesRead > 0 else {
                throw VMError.message("The source ended before all \(total) bytes were copied.")
            }

            var written = 0
            while written < bytesRead {
                try Task.checkCancellation()
                let bytesWritten = buffer.withUnsafeBytes { bytes in
                    importWrite(outputFD, bytes.baseAddress?.advanced(by: written), bytesRead - written)
                }
                if bytesWritten < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    throw fileError(code, operation: "write", source: false)
                }
                guard bytesWritten > 0 else {
                    throw VMError.message("The destination stopped accepting data before the import completed.")
                }
                written += bytesWritten
            }
            copied += UInt64(bytesRead)
            let now = Date()
            if now.timeIntervalSince(lastUpdate) >= 0.2 {
                lastUpdate = now
                progress?(copied, total)
            }
        }

        var extraByte: UInt8 = 0
        var trailingRead: Int
        repeat {
            trailingRead = withUnsafeMutablePointer(to: &extraByte) {
                importRead(inputFD, $0, 1)
            }
        } while trailingRead < 0 && errno == EINTR
        if trailingRead < 0 {
            throw fileError(errno, operation: "read", source: true)
        }
        guard trailingRead == 0 else {
            throw VMError.message("The source grew while it was being copied. Try again after it finishes saving.")
        }
        guard importFsync(outputFD) == 0 else {
            throw fileError(errno, operation: "write", source: false)
        }
        var destinationInfo = stat()
        guard importFstat(outputFD, &destinationInfo) == 0 else {
            throw fileError(errno, operation: "write", source: false)
        }
        guard destinationInfo.st_size >= 0, UInt64(destinationInfo.st_size) == total else {
            throw VMError.message("The imported file size did not match the source. The incomplete copy was removed.")
        }
        let outputClose = importClose(outputFD)
        outputFD = -1
        guard outputClose == 0 else { throw fileError(errno, operation: "write", source: false) }
        let inputClose = importClose(inputFD)
        inputFD = -1
        guard inputClose == 0 else { throw fileError(errno, operation: "read", source: true) }
        complete = true
        progress?(copied, total)
    }
}

private func importOpen(_ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: mode_t) -> Int32 {
    #if canImport(Darwin)
    Darwin.open(path, flags, mode)
    #else
    Glibc.open(path, flags, mode)
    #endif
}

private func importRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    #if canImport(Darwin)
    Darwin.read(fd, buffer, count)
    #else
    Glibc.read(fd, buffer, count)
    #endif
}

private func importWrite(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
    #if canImport(Darwin)
    Darwin.write(fd, buffer, count)
    #else
    Glibc.write(fd, buffer, count)
    #endif
}

private func importClose(_ fd: Int32) -> Int32 {
    #if canImport(Darwin)
    Darwin.close(fd)
    #else
    Glibc.close(fd)
    #endif
}

private func importFstat(_ fd: Int32, _ info: UnsafeMutablePointer<stat>) -> Int32 {
    #if canImport(Darwin)
    Darwin.fstat(fd, info)
    #else
    Glibc.fstat(fd, info)
    #endif
}

private func importFsync(_ fd: Int32) -> Int32 {
    #if canImport(Darwin)
    Darwin.fsync(fd)
    #else
    Glibc.fsync(fd)
    #endif
}

private func fileError(_ code: Int32, operation: String, source: Bool) -> VMError {
    if code == ENOSPC || code == EDQUOT {
        return .message("Not enough storage to complete the import. Free space and try again.")
    }
    if code == EACCES || code == EPERM || code == EROFS {
        return .message(source
            ? "Permission denied while reading the selected file. Re-select it in Files and try again."
            : "Permission denied while writing the imported file. Check the app's available storage and try again.")
    }
    if code == EEXIST {
        return .message("The destination already exists. The existing file was left unchanged.")
    }
    let detail = String(cString: strerror(code))
    return .message("Could not \(operation) the \(source ? "selected source" : "destination") file (\(detail)).")
}
