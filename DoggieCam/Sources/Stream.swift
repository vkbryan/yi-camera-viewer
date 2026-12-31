// Native RTSP (over TCP) client + H.264 depacketizer + VideoToolbox decoder.
// No third-party dependencies.

import Foundation
import VideoToolbox
import CoreMedia
import CryptoKit

struct StreamError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Socket

final class TCPSocket {
    private var fd: Int32 = -1
    private var buffer = [UInt8]()
    private var start = 0
    private var chunk = [UInt8](repeating: 0, count: 65536)
    /// Once this passes, reads fail even if data is still trickling in.
    var deadline = Date.distantFuture

    init(host: String, port: Int, timeout: Int) throws {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list else {
            throw StreamError("Can't find a camera at \(host).")
        }
        defer { freeaddrinfo(list) }
        var ai: UnsafeMutablePointer<addrinfo>? = first
        while let a = ai {
            let s = socket(a.pointee.ai_family, a.pointee.ai_socktype, a.pointee.ai_protocol)
            if s >= 0 {
                if TCPSocket.connect(s, a.pointee.ai_addr, a.pointee.ai_addrlen, timeout) { fd = s; break }
                Darwin.close(s)
            }
            ai = a.pointee.ai_next
        }
        guard fd >= 0 else {
            throw StreamError("Couldn't reach the camera at \(host). Check that it's powered on and the IP address is right.")
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setReadTimeout(timeout)
    }

    func setReadTimeout(_ seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func connect(_ s: Int32, _ addr: UnsafeMutablePointer<sockaddr>, _ len: socklen_t, _ timeout: Int) -> Bool {
        let flags = fcntl(s, F_GETFL)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
        defer { _ = fcntl(s, F_SETFL, flags) }
        if Darwin.connect(s, addr, len) == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, Int32(timeout * 1000)) == 1 else { return false }
        var err: Int32 = 0
        var l = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &l)
        return err == 0
    }

    /// Unblocks a pending read from another thread. Writing still works, so the session can be ended properly.
    func interrupt() { if fd >= 0 { shutdown(fd, SHUT_RD) } }

    /// The camera's address, with a different port.
    func peerAddress(port: UInt16) -> (sockaddr_storage, socklen_t)? {
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) == 0 }
        }
        guard ok else { return nil }
        withUnsafeMutableBytes(of: &address) { $0.storeBytes(of: port.bigEndian, toByteOffset: 2, as: UInt16.self) }
        return (address, length)
    }

    /// Waits for data here or on `other`, and says which of them has some.
    func wait(with other: Int32, milliseconds: Int32) -> (here: Bool, other: Bool) {
        if start < buffer.count { return (true, false) }
        var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: other, events: Int16(POLLIN), revents: 0)]
        guard poll(&fds, 2, milliseconds) > 0 else { return (false, false) }
        return (fds[0].revents != 0, fds[1].revents != 0)
    }

    func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    deinit { close() }

    func write(_ text: String) throws {
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 { throw StreamError("Lost connection to the camera.") }
            sent += n
        }
    }

    private func fill() throws {
        if start > 0 && start == buffer.count {
            buffer.removeAll(keepingCapacity: true); start = 0
        } else if start > 1 << 20 {
            buffer.removeFirst(start); start = 0
        }
        let n = recv(fd, &chunk, chunk.count, 0)
        if n <= 0 || Date() > deadline { throw StreamError("The camera stopped sending video.") }
        buffer.append(contentsOf: chunk[0..<n])
    }

    private func ensure(_ n: Int) throws {
        while buffer.count - start < n { try fill() }
    }

    func peekByte() throws -> UInt8 {
        try ensure(1)
        return buffer[start]
    }

    func read(_ n: Int) throws -> [UInt8] {
        try ensure(n)
        let out = Array(buffer[start..<start + n])
        start += n
        return out
    }

    /// Reads up to and including the blank line that ends an RTSP header block.
    func readHeaderBlock() throws -> String {
        var scanned = start
        while true {
            if buffer.count >= 4 {
                var i = max(scanned, start)
                while i + 3 < buffer.count {
                    if buffer[i] == 13 && buffer[i + 1] == 10 && buffer[i + 2] == 13 && buffer[i + 3] == 10 {
                        let text = String(decoding: buffer[start..<i], as: UTF8.self)
                        start = i + 4
                        return text
                    }
                    i += 1
                }
                scanned = max(start, buffer.count - 3)
            }
            if buffer.count - start > 65536 { throw StreamError("The camera sent an unexpected reply.") }
            try fill()
        }
    }
}

/// The pair of local UDP ports that RTP video and its RTCP reports arrive on.
final class UDPReceiver {
    let port: UInt16
    let fd: Int32
    private let reports: Int32 // never read: it only needs to exist, so the reports aren't bounced back to the camera
    private var datagram = [UInt8](repeating: 0, count: 65536)

    init(family: Int32) throws {
        for _ in 0..<50 {
            let port = UInt16.random(in: 25000..<32000) * 2 // RTP uses an even port, RTCP the one after it
            guard let a = UDPReceiver.bound(family, port) else { continue }
            guard let b = UDPReceiver.bound(family, port + 1) else { Darwin.close(a); continue }
            self.port = port; fd = a; reports = b
            var size: Int32 = 2 << 20
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
            return
        }
        throw StreamError("Couldn't open a port to receive video.")
    }

    private static func bound(_ family: Int32, _ port: UInt16) -> Int32? {
        let s = socket(family, SOCK_DGRAM, 0)
        guard s >= 0 else { return nil }
        var address = sockaddr_storage() // all zeros means any local address
        let length = family == AF_INET6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size
        address.ss_len = UInt8(length)
        address.ss_family = sa_family_t(family)
        withUnsafeMutableBytes(of: &address) { $0.storeBytes(of: port.bigEndian, toByteOffset: 2, as: UInt16.self) }
        let ok = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(length)) == 0 }
        }
        if !ok { Darwin.close(s); return nil }
        return s
    }

    /// Accepts packets only from the camera, and sends it one so that firewalls see the video as a reply.
    func connect(to peer: (sockaddr_storage, socklen_t)) {
        var address = peer.0
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, peer.1) }
        }
        let hello: [UInt8] = [0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] // an empty RTP packet
        _ = send(fd, hello, hello.count, 0)
    }

    func read() -> [UInt8]? {
        let n = recv(fd, &datagram, datagram.count, MSG_DONTWAIT)
        return n > 0 ? Array(datagram[0..<n]) : nil
    }

    deinit { Darwin.close(fd); Darwin.close(reports) }
}

// MARK: - RTSP

struct RTSPResponse {
    var status: Int
    var headers: [String: String]
    var body: String
}

/// HTTP-style Basic/Digest authentication for RTSP.
struct RTSPAuth {
    let username: String
    let password: String
    var digest = false
    var realm = ""
    var nonce = ""
    var opaque: String?
    var qopAuth = false
    var nc = 0

    init?(username: String, password: String, challenge: String) {
        self.username = username
        self.password = password
        let lines = challenge.components(separatedBy: "\n")
        if let d = lines.first(where: { $0.lowercased().hasPrefix("digest") }) {
            digest = true
            let params = RTSPAuth.parse(String(d.dropFirst(6)))
            realm = params["realm"] ?? ""
            nonce = params["nonce"] ?? ""
            opaque = params["opaque"]
            qopAuth = (params["qop"] ?? "").split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == "auth" }
        } else if !lines.contains(where: { $0.lowercased().hasPrefix("basic") }) {
            return nil
        }
    }

    private static func parse(_ s: String) -> [String: String] {
        var out = [String: String]()
        let regex = try! NSRegularExpression(pattern: #"(\w+)\s*=\s*(?:"([^"]*)"|([^,\s]*))"#)
        for m in regex.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let k = Range(m.range(at: 1), in: s) else { continue }
            let v = Range(m.range(at: 2), in: s) ?? Range(m.range(at: 3), in: s)
            out[s[k].lowercased()] = v.map { String(s[$0]) } ?? ""
        }
        return out
    }

    private static func md5(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    mutating func header(method: String, uri: String) -> String {
        guard digest else {
            return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        }
        let ha1 = RTSPAuth.md5("\(username):\(realm):\(password)")
        let ha2 = RTSPAuth.md5("\(method):\(uri)")
        var h = "Digest username=\"\(username)\", realm=\"\(realm)\", nonce=\"\(nonce)\", uri=\"\(uri)\""
        if qopAuth {
            nc += 1
            let ncs = String(format: "%08x", nc)
            let cnonce = String(format: "%08x", UInt32.random(in: 0...UInt32.max))
            h += ", qop=auth, nc=\(ncs), cnonce=\"\(cnonce)\", response=\"\(RTSPAuth.md5("\(ha1):\(nonce):\(ncs):\(cnonce):auth:\(ha2)"))\""
        } else {
            h += ", response=\"\(RTSPAuth.md5("\(ha1):\(nonce):\(ha2)"))\""
        }
        if let opaque { h += ", opaque=\"\(opaque)\"" }
        return h
    }
}

final class RTSPClient {
    private let socket: TCPSocket
    private let url: String
    private let username: String
    private let password: String
    private var cseq = 0
    private var session: String?
    private var auth: RTSPAuth?
    private let udp: Bool
    /// Whether the camera got as far as being asked for video, and whether any arrived.
    private(set) var askedForVideo = false
    private(set) var gotVideo = false

    /// How long video may stop before the connection counts as dead. It never recovers by itself.
    private static let stallLimit = 3

    init(socket: TCPSocket, url: String, username: String, password: String, udp: Bool) {
        self.udp = udp
        self.socket = socket
        self.url = url
        self.username = username
        self.password = password
    }

    /// Negotiates the session and then delivers RTP packets from the video channel until an error occurs.
    func play(sprops: (([UInt8], [UInt8])?) -> Void, isCancelled: () -> Bool, packet: ([UInt8]) -> Void) throws {
        _ = try request("OPTIONS", url)
        let describe = try request("DESCRIBE", url, ["Accept": "application/sdp"])
        let sdp = SDP(describe.body)
        guard sdp.hasVideo else { throw StreamError("The camera didn't offer a video stream.") }
        sprops(sdp.parameterSets)

        var base = describe.headers["content-base"] ?? describe.headers["content-location"] ?? url
        if !base.hasSuffix("/") { base += "/" }
        let track: String
        switch sdp.control {
        case nil, "*": track = url
        case let c? where c.lowercased().hasPrefix("rtsp://"): track = c
        case let c?: track = base + c
        }

        askedForVideo = true
        var receiver: UDPReceiver?
        var transport = "RTP/AVP/TCP;unicast;interleaved=0-1"
        if udp {
            guard let family = socket.peerAddress(port: 0)?.0.ss_family else { throw StreamError("Lost connection to the camera.") }
            let r = try UDPReceiver(family: Int32(family))
            receiver = r
            transport = "RTP/AVP;unicast;client_port=\(r.port)-\(r.port + 1)"
        }
        let setup = try request("SETUP", track, ["Transport": transport])
        guard let s = setup.headers["session"] else { throw StreamError("The camera didn't start a session.") }
        session = s.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces)
        // Without this the camera keeps sending UDP video for about a minute after the connection closes.
        defer { try? send("TEARDOWN", url) }

        if let receiver {
            let port = setup.headers["transport"]?.components(separatedBy: "server_port=").dropFirst().first
                .flatMap { UInt16($0.prefix { $0.isNumber }) }
            guard let port, let peer = socket.peerAddress(port: port) else {
                throw StreamError("The camera didn't say where its video comes from.")
            }
            receiver.connect(to: peer)
        }
        _ = try request("PLAY", url, ["Range": "npt=0.000-"])

        if let receiver {
            try receive(from: receiver, isCancelled: isCancelled, packet: packet)
        } else {
            try receiveInterleaved(isCancelled: isCancelled, packet: packet)
        }
    }

    private func receive(from receiver: UDPReceiver, isCancelled: () -> Bool, packet: ([UInt8]) -> Void) throws {
        var lastKeepalive = Date()
        var deadline = Date(timeIntervalSinceNow: 5)
        while !isCancelled() {
            let ready = socket.wait(with: receiver.fd, milliseconds: 500)
            if ready.other {
                while let p = receiver.read() {
                    packet(p)
                    gotVideo = true
                    deadline = Date(timeIntervalSinceNow: Double(Self.stallLimit))
                }
            }
            if ready.here { _ = try readResponse() } // keep-alive replies, or the camera hanging up
            if Date() > deadline { throw StreamError("The camera stopped sending video.") }
            try keepAlive(&lastKeepalive)
        }
    }

    private func receiveInterleaved(isCancelled: () -> Bool, packet: ([UInt8]) -> Void) throws {
        var lastKeepalive = Date()
        // A stalled camera can stop partway through a packet and still send RTCP reports,
        // so the socket timeout alone doesn't notice. Only video moves the deadline.
        socket.deadline = Date(timeIntervalSinceNow: 8)
        while !isCancelled() {
            if try socket.peekByte() == 0x24 { // '$' interleaved binary frame
                let h = try socket.read(4)
                let payload = try socket.read(Int(h[2]) << 8 | Int(h[3]))
                if h[1] == 0 {
                    packet(payload)
                    if !gotVideo { gotVideo = true; socket.setReadTimeout(Self.stallLimit) }
                    socket.deadline = Date(timeIntervalSinceNow: Double(Self.stallLimit))
                }
            } else {
                _ = try readResponse() // keep-alive replies
            }
            try keepAlive(&lastKeepalive)
        }
    }

    private func keepAlive(_ last: inout Date) throws {
        guard Date().timeIntervalSince(last) > 25 else { return }
        try send("GET_PARAMETER", url)
        last = Date()
    }

    private func send(_ method: String, _ uri: String, _ extra: [String: String] = [:]) throws {
        cseq += 1
        var lines = ["\(method) \(uri) RTSP/1.0", "CSeq: \(cseq)", "User-Agent: DoggieCam/1.0"]
        if let session { lines.append("Session: \(session)") }
        if auth != nil { lines.append("Authorization: \(auth!.header(method: method, uri: uri))") }
        for (k, v) in extra { lines.append("\(k): \(v)") }
        try socket.write(lines.joined(separator: "\r\n") + "\r\n\r\n")
    }

    private func request(_ method: String, _ uri: String, _ extra: [String: String] = [:]) throws -> RTSPResponse {
        var retried = false
        while true {
            try send(method, uri, extra)
            var r = try readResponse()
            while r.status == -1 { r = try readResponse() } // skipped an interleaved frame
            if r.status == 401 {
                if username.isEmpty {
                    throw StreamError("The camera needs a username and password. Add them in Settings.")
                }
                if retried || auth != nil && !(r.headers["www-authenticate"] ?? "").lowercased().contains("stale=true") {
                    throw StreamError("The camera rejected the username or password.")
                }
                guard let a = RTSPAuth(username: username, password: password, challenge: r.headers["www-authenticate"] ?? "") else {
                    throw StreamError("The camera asked for an unsupported login method.")
                }
                auth = a
                retried = true
                continue
            }
            guard r.status == 200 else { throw StreamError("The camera refused the stream (\(method) → \(r.status)).") }
            return r
        }
    }

    /// Reads one RTSP response. Returns status -1 if an interleaved frame was skipped instead.
    private func readResponse() throws -> RTSPResponse {
        if try socket.peekByte() == 0x24 {
            let h = try socket.read(4)
            _ = try socket.read(Int(h[2]) << 8 | Int(h[3]))
            return RTSPResponse(status: -1, headers: [:], body: "")
        }
        let block = try socket.readHeaderBlock()
        var lines = block.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ")
        guard statusLine.count >= 2, statusLine[0].hasPrefix("RTSP/"), let status = Int(statusLine[1]) else {
            throw StreamError("This doesn't look like a yi-hack camera stream. Is RTSP turned on?")
        }
        var headers = [String: String]()
        for line in lines {
            guard let c = line.firstIndex(of: ":") else { continue }
            let k = line[..<c].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
            headers[k] = headers[k].map { $0 + "\n" + v } ?? v
        }
        var body = ""
        if let len = Int(headers["content-length"] ?? ""), len > 0 {
            body = String(decoding: try socket.read(len), as: UTF8.self)
        }
        return RTSPResponse(status: status, headers: headers, body: body)
    }
}

struct SDP {
    var hasVideo = false
    var control: String?
    var parameterSets: ([UInt8], [UInt8])?

    init(_ text: String) {
        var inVideo = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("m=") {
                inVideo = line.hasPrefix("m=video")
                hasVideo = hasVideo || inVideo
                continue
            }
            guard inVideo else { continue }
            if line.hasPrefix("a=control:") {
                control = String(line.dropFirst(10))
            } else if line.hasPrefix("a=fmtp:"), let r = line.range(of: "sprop-parameter-sets=") {
                let value = line[r.upperBound...].prefix { $0 != ";" }
                let sets = value.split(separator: ",").compactMap { SDP.base64($0) }
                if sets.count >= 2 { parameterSets = (sets[0], sets[1]) }
            }
        }
    }

    private static func base64(_ s: Substring) -> [UInt8]? {
        var str = String(s)
        while str.count % 4 != 0 { str += "=" }
        return Data(base64Encoded: str).map { [UInt8]($0) }
    }
}

// MARK: - H.264 RTP depacketizer (RFC 6184)

final class H264Depacketizer {
    var onAccessUnit: ([[UInt8]]) -> Void = { _ in }
    /// Something was lost, so frames can't be trusted until the next complete keyframe.
    var onLoss: () -> Void = {}
    private var damaged = false   // part of the current frame is missing
    private var startLost = false // packets went missing just before the current frame
    private var nals = [[UInt8]]()
    private var fragment: [UInt8]?
    private var timestamp: UInt32?
    private var lastSeq: UInt16?

    func handle(_ p: [UInt8]) {
        guard p.count > 12, p[0] >> 6 == 2 else { return }
        let marker = p[1] & 0x80 != 0
        let seq = UInt16(p[2]) << 8 | UInt16(p[3])
        let ts = UInt32(p[4]) << 24 | UInt32(p[5]) << 16 | UInt32(p[6]) << 8 | UInt32(p[7])
        var offset = 12 + 4 * Int(p[0] & 0x0f)
        if p[0] & 0x10 != 0 {
            guard p.count >= offset + 4 else { return }
            offset += 4 + (Int(p[offset + 2]) << 8 | Int(p[offset + 3])) * 4
        }
        var end = p.count
        if p[0] & 0x20 != 0 { end -= Int(p[end - 1]) }
        guard offset < end else { return }

        var gap = false
        if let last = lastSeq {
            let step = Int16(bitPattern: seq &- last)
            if step <= 0 { return } // a late or repeated packet, already counted as lost
            gap = step > 1
        }
        lastSeq = seq
        if gap { fragment = nil; damaged = true; onLoss() }
        if timestamp != ts {
            flush()
            startLost = gap
        }
        timestamp = ts

        let type = p[offset] & 0x1f
        switch type {
        case 1...23:
            nals.append(Array(p[offset..<end]))
        case 24: // STAP-A
            var i = offset + 1
            while i + 2 <= end {
                let size = Int(p[i]) << 8 | Int(p[i + 1])
                i += 2
                guard size > 0, i + size <= end else { break }
                nals.append(Array(p[i..<i + size]))
                i += size
            }
        case 28: // FU-A
            guard end - offset > 2 else { return }
            let header = p[offset + 1]
            if header & 0x80 != 0 {
                fragment = [(p[offset] & 0xe0) | (header & 0x1f)]
            }
            guard fragment != nil else { return }
            fragment!.append(contentsOf: p[(offset + 2)..<end])
            if header & 0x40 != 0 {
                nals.append(fragment!)
                fragment = nil
            }
        default:
            break
        }
        if marker { flush() }
    }

    private func flush() {
        if startLost, let slice = nals.first(where: { (1...5).contains($0[0] & 0x1f) }) {
            // A frame's first slice starts at block 0, which is coded as a leading 1 bit.
            if slice.count < 2 || slice[1] & 0x80 == 0 { damaged = true }
        }
        if !nals.isEmpty && !damaged { onAccessUnit(nals) }
        nals.removeAll()
        damaged = false
        startLost = false
    }
}

// MARK: - Decoder

final class H264Decoder {
    var onFrame: (CVPixelBuffer) -> Void = { _ in }
    private var sps: [UInt8]?
    private var pps: [UInt8]?
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    /// While true, nothing is shown and the last good picture stays up.
    private(set) var waitingForKeyframe = true

    func waitForKeyframe() { waitingForKeyframe = true }

    func setParameterSets(_ s: [UInt8], _ p: [UInt8]) {
        if s != sps || p != pps { sps = s; pps = p; reset() }
    }

    private func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        waitingForKeyframe = true
    }

    func decode(_ nals: [[UInt8]]) {
        var frame = [[UInt8]]()
        var keyframe = false
        for nal in nals where !nal.isEmpty {
            switch nal[0] & 0x1f {
            case 7: if nal != sps { sps = nal; reset() }
            case 8: if nal != pps { pps = nal; reset() }
            case 5: keyframe = true; frame.append(nal)
            case 1: frame.append(nal)
            default: break // SEI, AUD, etc.
            }
        }
        guard !frame.isEmpty, makeSessionIfNeeded(), let session, let format else { return }
        if waitingForKeyframe {
            guard keyframe else { return }
            waitingForKeyframe = false
        }

        var data = [UInt8]()
        data.reserveCapacity(frame.reduce(0) { $0 + $1.count + 4 })
        for nal in frame {
            let n = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: n) { data.append(contentsOf: $0) }
            data.append(contentsOf: nal)
        }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: data.count, flags: 0, blockBufferOut: &block) == noErr,
              let block,
              data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count) }) == noErr
        else { return }

        var sample: CMSampleBuffer?
        var size = data.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample
        else { return }

        let onFrame = self.onFrame
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr, let image { onFrame(image) }
        }
        if status == kVTInvalidSessionErr { reset() }
    }

    private func makeSessionIfNeeded() -> Bool {
        if session != nil { return true }
        guard let sps, let pps else { return false }
        var fmt: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { s in
            pps.withUnsafeBufferPointer { p in
                let pointers = [s.baseAddress!, p.baseAddress!]
                let sizes = [s.count, p.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            }
        }
        guard status == noErr, let fmt else { return false }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var s: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt, decoderSpecification: nil,
                                           imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                           decompressionSessionOut: &s) == noErr, let s
        else { return false }
        format = fmt
        session = s
        waitingForKeyframe = true
        return true
    }

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }
}

// MARK: - Stream controller

/// Runs the connection on a background thread and reconnects automatically.
final class CameraStream {
    enum Status { case connecting, live(reduced: Bool), failed(String) }

    var onFrame: (CVPixelBuffer) -> Void = { _ in }
    var onStatus: (Status) -> Void = { _ in }

    private final class Run {
        private let lock = NSLock()
        private var _cancelled = false
        let finished = DispatchSemaphore(value: 0)
        var socket: TCPSocket?
        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
        func cancel() {
            lock.lock(); _cancelled = true; let s = socket; lock.unlock()
            s?.interrupt()
        }
        func attach(_ s: TCPSocket?) { lock.lock(); socket = s; lock.unlock() }
    }

    private var current: Run?

    /// `preferUDP` is for HD: over TCP the camera drops a viewer for good whenever its Wi-Fi briefly falls behind.
    /// UDP loses a few packets instead. If no video gets through, the next attempt uses the other method.
    /// `fallbackPath` is a lighter stream to switch to when too much is lost to show a steady picture.
    func start(host: String, port: Int, path: String, username: String, password: String, preferUDP: Bool,
               fallbackPath: String? = nil) {
        stop()
        let run = Run()
        current = run
        let thread = Thread { [weak self] in
            defer { run.finished.signal() }
            var udp = preferUDP
            var reduced = false
            while !run.cancelled {
                self?.report(.connecting, run)
                let url = "rtsp://\(host):\(port)/\(reduced ? fallbackPath ?? path : path)"
                let canReduce = udp && !reduced && fallbackPath != nil
                let isReduced = reduced
                var tooLossy = false
                var client: RTSPClient?
                var hadVideo: Bool { client?.gotVideo ?? false }
                do {
                    let socket = try TCPSocket(host: host, port: port, timeout: 8)
                    run.attach(socket)
                    defer { run.attach(nil); socket.close() }
                    if run.cancelled { break }

                    let decoder = H264Decoder()
                    var live = false
                    decoder.onFrame = { [weak self] image in
                        DispatchQueue.main.async {
                            guard let self, self.current === run else { return }
                            if !live { live = true; self.onStatus(.live(reduced: isReduced)) }
                            self.onFrame(image)
                        }
                    }
                    let depacketizer = H264Depacketizer()
                    depacketizer.onAccessUnit = { decoder.decode($0) }
                    depacketizer.onLoss = { decoder.waitForKeyframe() }
                    // Seconds the picture has been on hold. Good video slowly pays it back,
                    // so both one long hold and many short ones count as too lossy.
                    var held = 0.0
                    var lastPacket = Date()
                    let c = RTSPClient(socket: socket, url: url, username: username, password: password, udp: udp)
                    client = c
                    try c.play(sprops: { if let p = $0 { decoder.setParameterSets(p.0, p.1) } },
                               isCancelled: { run.cancelled || tooLossy },
                               packet: {
                                   depacketizer.handle($0)
                                   let now = Date()
                                   let elapsed = now.timeIntervalSince(lastPacket)
                                   lastPacket = now
                                   held = decoder.waitingForKeyframe ? held + elapsed : max(0, held - elapsed / 4)
                                   if canReduce && held > 5 { tooLossy = true }
                               })
                    if tooLossy { reduced = true; udp = false; continue }
                } catch {
                    if run.cancelled { break }
                    if hadVideo { // it was working, so reconnect at once and keep the last picture up
                        Thread.sleep(forTimeInterval: 0.3)
                        continue
                    }
                    if preferUDP, !reduced, client?.askedForVideo == true { udp.toggle() }
                    self?.report(.failed(error.localizedDescription), run)
                }
                for _ in 0..<30 where !run.cancelled { Thread.sleep(forTimeInterval: 0.1) }
            }
        }
        thread.name = "RTSP"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// `wait` gives the camera a moment to be told, for when the app is about to quit.
    func stop(wait: Bool = false) {
        current?.cancel()
        if wait { _ = current?.finished.wait(timeout: .now() + 1) }
        current = nil
    }

    private func report(_ status: Status, _ run: Run) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.current === run else { return }
            self.onStatus(status)
        }
    }
}
