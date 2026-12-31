import CryptoKit
import Darwin
import Foundation

/// Only a detached, externally checkpointed OTA can replace Disk.img with
/// this non-bootable staging descriptor. It contains no paths or endpoints.
public struct VPhoneOTARangeDisk: Sendable {
    public let size: Int
    public let operation: String
    public let snapshot: String

    public init?(_ text: String) {
        let lines = text.components(separatedBy: "\n")
        guard lines.count == 5, lines[0] == "VPHONE-OTA-RANGE-1",
              let n = Int(lines[1]), n > 0, n <= 1 << 40, n % 512 == 0,
              !lines[2].isEmpty, lines[2].count <= 64,
              lines[2].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }),
              lines[3].hasPrefix("ota-"), lines[4].isEmpty,
              (try? VPhoneMachineSnapshots.requireValidName(lines[3])) != nil else { return nil }
        size = n
        operation = lines[2]
        snapshot = lines[3]
    }

    public static func staged(in directory: VPhoneConfinedDirectory, disk: VPhoneConfinedFile,
                              phase: VPhoneOTAUpdate.Phase) throws -> Self? {
        guard disk.size > 0, disk.size < 512 else { return nil }
        let bad = VPhoneOTAUpdate.Failure("Invalid or stale OTA staging descriptor or external checkpoint.")
        var bytes = [UInt8](repeating: 0, count: Int(disk.size))
        guard pread(disk.descriptor, &bytes, bytes.count, 0) == bytes.count,
              let text = String(bytes: bytes, encoding: .utf8), let descriptor = Self(text) else { throw bad }
        let machine = try directory.path
        let url = URL(fileURLWithPath: machine)
        let journal = url.deletingLastPathComponent().appendingPathComponent(".ota-updates")
            .appendingPathComponent(url.lastPathComponent)
        let pinned = try VPhoneConfinedDirectory.pin(absolutePath: journal.path, requireOwner: disk.owner)
        let file = try pinned.openRegularFile("Update.plist", requireOwner: disk.owner, requireSingleLink: true)
        guard file.size > 0, file.size <= 16 << 20 else { throw bad }
        let data = try FileHandle(fileDescriptor: file.descriptor, closeOnDealloc: false).read(upToCount: Int(file.size)) ?? Data()
        let record = try PropertyListDecoder().decode(VPhoneOTAUpdate.Record.self, from: data)
        guard record.phase == phase, record.machinePath == url.resolvingSymlinksInPath().path, record.externalSnapshot == true,
              record.networkIsolated == true, record.snapshot == descriptor.snapshot,
              record.operationID == descriptor.operation else { throw bad }
        return descriptor
    }
}

/// DiskImages reads a loopback URL minted by the installer. Only the installer
/// controls the URL, headers and shadow path. All source reads use pinned FDs.
public final class VPhoneOTARangeServer: @unchecked Sendable {
    static let block = 1 << 20
    private let base: VPhoneConfinedFile
    private let ready: VPhoneConfinedFile
    private let requests: VPhoneConfinedDirectory
    private let size: Int
    private let listener: DispatchSourceRead
    private let token = UUID().uuidString + UUID().uuidString
    private let lock = NSLock()
    private var digests = [Int: SHA256.Digest]()
    private var cached = [Int: Data]()
    private var failed = false
    private var closed = false
    private var reads = 0
    private var bytes = 0
    private var misses = 0
    private static let connectionLimit = 64
    private var clients = Set<Int32>()
    public let url: URL

    public init(_ disk: VPhoneOTARangeDisk, directory: VPhoneConfinedDirectory, owner: uid_t) throws {
        size = disk.size
        base = try directory.openRegularFile("OTABase.img", requireOwner: owner, requireSingleLink: true)
        ready = try directory.openRegularFile("OTAReady", requireOwner: owner, requireSingleLink: true)
        requests = try directory.directory("OTARequests")
        let bad = VPhoneOTAUpdate.Failure("Could not open OTA range source.")
        guard base.size == size, ready.size == (size + Self.block - 1) / Self.block + 1,
              try requests.metadata().st_uid == owner, try !directory.exists("OTA.shadow") else { throw bad }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw bad }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(address.sin_len)
        let ok = withUnsafeMutablePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len) == 0 && listen(fd, 128) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        guard ok, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              let endpoint = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/\(token)/Disk.img")
        else {
            Darwin.close(fd)
            throw bad
        }
        url = endpoint
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "VPhone.OTA.listener"))
        listener.setCancelHandler { Darwin.close(fd) }
        listener.setEventHandler { [weak self] in
            guard let self else { return }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            // DiskImages treats a reset as a disk I/O failure. Leave excess
            // connections in the listen backlog until a worker is available.
            let started = lock.withLock {
                guard !closed else { return false }
                clients.insert(client)
                if clients.count == Self.connectionLimit { listener.suspend() }
                return true
            }
            guard started else { Darwin.close(client); return }
            // A persistent connection may block in recv for minutes. Do not
            // consume the shared GCD pool needed by extraction and cleanup.
            Thread.detachNewThread { [self] in
                defer {
                    lock.withLock {
                        if clients.count == Self.connectionLimit { listener.resume() }
                        clients.remove(client)
                    }
                    Darwin.close(client)
                }
                serve(client)
            }
        }
        listener.resume()
    }

    public func stop() {
        lock.withLock {
            closed = true
            for client in clients { _ = shutdown(client, SHUT_RDWR) }
        }
        listener.cancel()
    }

    deinit { listener.cancel() }

    private func flag(_ index: Int) throws -> UInt8 {
        var byte: UInt8 = 0
        guard pread(ready.descriptor, &byte, 1, off_t(index)) == 1, byte <= 1 else {
            throw VPhoneOTAUpdate.Failure("OTA fetch failed or was interrupted.")
        }
        return byte
    }

    private func readBlock(_ index: Int) throws -> Data {
        let offset = index * Self.block
        var data = Data(count: min(Self.block, size - offset))
        let expected = data.count
        let n = data.withUnsafeMutableBytes { pread(base.descriptor, $0.baseAddress!, expected, off_t(offset)) }
        guard n == expected else { throw VPhoneOTAUpdate.Failure("Short OTA block read.") }
        return data
    }

    private func blockData(_ index: Int) throws -> Data {
        try lock.withLock {
            guard !closed else { throw VPhoneOTAUpdate.Failure("Closed OTA source.") }
            if let data = cached[index] { return data }
            if try flag(index) == 0 {
                // A directory entry is just a hint. Never write to a caller-supplied file.
                guard mkdirat(requests.descriptor, String(index), 0o700) == 0 || errno == EEXIST else {
                    throw VPhoneOTAUpdate.Failure("Cannot request a missing OTA block.")
                }
                misses += 1
                let end = ContinuousClock.now + .seconds(45)
                while try flag(index) == 0 {
                    guard try flag(Int(ready.size) - 1) == 0, ContinuousClock.now < end else {
                        if try flag(index) == 1 { break }
                        throw VPhoneOTAUpdate.Failure("Missing OTA block \(index).")
                    }
                    usleep(2_000)
                }
            }
            let data = try readBlock(index)
            let hash = SHA256.hash(data: data)
            if let old = digests[index], old != hash { throw VPhoneOTAUpdate.Failure("OTA block changed.") }
            digests[index] = hash
            if cached.count >= 64 { cached.removeAll(keepingCapacity: true) }
            cached[index] = data
            return data
        }
    }

    /// Called only after ejection. Check every consumed block against the
    /// completed backing file before handing its shadow to the coordinator.
    public func finish(in directory: VPhoneConfinedDirectory) throws {
        stop()
        let end = ContinuousClock.now + .seconds(600)
        while try flag(Int(ready.size) - 1) == 0 {
            guard ContinuousClock.now < end else { throw VPhoneOTAUpdate.Failure("OTA pull did not finish.") }
            usleep(100_000)
        }
        try lock.withLock {
            guard !failed, !digests.isEmpty, try directory.refersTo("OTABase.img", file: base),
                  try directory.refersTo("OTAReady", file: ready) else { throw VPhoneOTAUpdate.Failure("OTA range source changed or failed.") }
            var flags = [UInt8](repeating: 0, count: Int(ready.size))
            guard pread(ready.descriptor, &flags, flags.count, 0) == flags.count,
                  flags.allSatisfy({ $0 == 1 }) else {
                throw VPhoneOTAUpdate.Failure("Incomplete OTA baseline.")
            }
            cached.removeAll()
            for (i, hash) in digests {
                guard try flag(i) == 1, try SHA256.hash(data: readBlock(i)) == hash else {
                    throw VPhoneOTAUpdate.Failure("OTA baseline differs from an installation read.")
                }
            }
            print("[cfw] OTA range reads: \(reads) requests, \(bytes) bytes, \(digests.count) blocks, \(misses) demand misses")
        }
    }

    static func interval(_ header: String, size: Int) -> Range<Int>? {
        guard header.hasPrefix("bytes=") else { return nil }
        let pair = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard pair.count == 2, pair.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let start, end: Int
        if pair[0].isEmpty {
            guard let count = Int(pair[1]), count > 0 else { return nil }
            start = size - min(size, count)
            end = size
        } else {
            guard let offset = Int(pair[0]), offset >= 0 else { return nil }
            start = offset
            if pair[1].isEmpty { end = size }
            else {
                guard let last = Int(pair[1]), last >= start else { return nil }
                end = min(last, size - 1) + 1
            }
        }
        guard start < end else { return nil }
        return start..<end
    }

    private func serve(_ fd: Int32) {
        var one: Int32 = 1
        // The disk may be idle during payload validation and long patch passes.
        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, 4)
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            _ = setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
        func sendBytes(_ data: Data) -> Bool {
            data.withUnsafeBytes { buf in
                var written = 0
                while written < buf.count {
                    let n = Darwin.send(fd, buf.baseAddress!.advanced(by: written), buf.count - written, 0)
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { return false }
                    written += n
                }
                return true
            }
        }
        var buf = [UInt8](repeating: 0, count: 8192)
        let separator = Data([13, 10, 13, 10])
        var pending = Data()
        while !lock.withLock({ closed }) {
            // A read may contain a partial header or several pipelined
            // requests. Consume exactly one header and retain the remainder.
            while pending.range(of: separator) == nil {
                let room = buf.count - pending.count
                guard room > 0 else { return }
                let n = Darwin.recv(fd, &buf, room, 0)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return }
                pending.append(contentsOf: buf.prefix(n))
            }
            guard let boundary = pending.range(of: separator) else { return }
            let lines = String(decoding: pending[..<boundary.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            pending.removeSubrange(..<boundary.upperBound)
            let words = lines[0].split(separator: " ")
            guard words.count == 3, words[1] == url.path, words[0] == "GET" || words[0] == "HEAD" else { return }
            let head = words[0] == "HEAD"
            let close = lines.contains { $0.lowercased() == "connection: close" }
                || lock.withLock { clients.count >= 48 }
            let ranges = lines.filter { $0.lowercased().hasPrefix("range:") }
            guard ranges.count <= 1 else { return }
            let interval = ranges.first.flatMap { Self.interval(String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces), size: size) }
            guard head || interval != nil else { return }
            let span = interval ?? 0..<size
            var response = "HTTP/1.1 " + (head ? "200 OK" : "206 Partial Content") + "\r\n"
            response += "Accept-Ranges: bytes\r\nContent-Type: application/octet-stream\r\nETag: \"\(token)\"\r\nContent-Length: \(span.count)\r\n"
            if !head { response += "Content-Range: bytes \(span.lowerBound)-\(span.upperBound - 1)/\(size)\r\n" }
            if close { response += "Connection: close\r\n" }
            guard sendBytes(Data((response + "\r\n").utf8)) else { return }
            if head {
                if close { return }
                continue
            }
            do {
                var offset = span.lowerBound
                while offset < span.upperBound {
                    let data = try blockData(offset / Self.block)
                    let first = offset % Self.block
                    let count = min(data.count - first, span.upperBound - offset)
                    guard sendBytes(data.subdata(in: first ..< (first + count))) else { return }
                    offset += count
                }
                lock.withLock { reads += 1; bytes += span.count }
                if close { return }
            } catch {
                lock.withLock { failed = true }
                return
            }
        }
    }
}
