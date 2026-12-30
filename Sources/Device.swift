import Foundation
import CoreGraphics
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// Top-left coordinates, independent of the window's scale and display density.
struct Pixel: Equatable {
    static let width = 954, height = 1696
    let x: Int, y: Int

    init?(_ x: Int, _ y: Int) {
        guard (0..<Self.width).contains(x), (0..<Self.height).contains(y) else { return nil }
        self.x = x
        self.y = y
    }

    // Elan touch reports inclusive axis maxima; it does not use display pixels.
    var touchX: Int { (x * 1248 + (Self.width - 1) / 2) / (Self.width - 1) }
    var touchY: Int { (y * 2208 + (Self.height - 1) / 2) / (Self.height - 1) }
}

/// Quarter turns clockwise applied to the picture of a tablet held sideways.
/// The tablet always reports its screen in portrait; only the Mac's view of it turns.
struct Turn: Equatable {
    let quarters: Int

    init(_ quarters: Int) { self.quarters = (quarters % 4 + 4) % 4 }

    var sideways: Bool { quarters % 2 == 1 }

    /// Width over height of the turned picture.
    var aspect: CGFloat {
        sideways ? CGFloat(Pixel.height) / CGFloat(Pixel.width) : CGFloat(Pixel.width) / CGFloat(Pixel.height)
    }

    /// The tablet pixel under a point of the turned picture.
    func pixel(at point: CGPoint, in size: CGSize) -> Pixel? {
        guard point.x >= 0, point.y >= 0, point.x < size.width, point.y < size.height else { return nil }
        let columns = sideways ? Pixel.height : Pixel.width, rows = sideways ? Pixel.width : Pixel.height
        let i = Int(point.x * CGFloat(columns) / size.width), j = Int(point.y * CGFloat(rows) / size.height)
        switch quarters {
        case 1: return Pixel(j, Pixel.height - 1 - i)
        case 2: return Pixel(Pixel.width - 1 - i, Pixel.height - 1 - j)
        case 3: return Pixel(Pixel.width - 1 - j, i)
        default: return Pixel(i, j)
        }
    }

    /// Where the centre of a tablet pixel lands on the turned picture.
    func point(of pixel: Pixel, in size: CGSize) -> CGPoint {
        let u = (CGFloat(pixel.x) + 0.5) / CGFloat(Pixel.width), v = (CGFloat(pixel.y) + 0.5) / CGFloat(Pixel.height)
        let s: CGFloat, t: CGFloat
        switch quarters {
        case 1: s = 1 - v; t = u
        case 2: s = 1 - u; t = 1 - v
        case 3: s = v; t = 1 - u
        default: s = u; t = v
        }
        return CGPoint(x: s * size.width, y: t * size.height)
    }
}

struct Touch: Equatable {
    let start: Pixel
    let end: Pixel?

    /// One type-B Linux multi-touch contact, including a final lift. The Move
    /// uses little-endian aarch64 input_event records with a 16-byte timeval.
    var packets: [Data] {
        func packet(_ events: [(UInt16, UInt16, Int)]) -> Data {
            var data = Data()
            for (type, code, value) in events + [(0, 0, 0)] {
                data.append(Data(count: 16))
                withUnsafeBytes(of: type.littleEndian) { data.append(contentsOf: $0) }
                withUnsafeBytes(of: code.littleEndian) { data.append(contentsOf: $0) }
                withUnsafeBytes(of: Int32(value).littleEndian) { data.append(contentsOf: $0) }
            }
            return data
        }
        var result = [packet([(1, 330, 1), (3, 47, 0), (3, 57, 30001),
                              (3, 53, start.touchX), (3, 54, start.touchY), (3, 58, 100), (3, 48, 17)])]
        if let end {
            for step in 1...10 {
                let x = start.touchX + (end.touchX - start.touchX) * step / 10
                let y = start.touchY + (end.touchY - start.touchY) * step / 10
                result.append(packet([(3, 47, 0), (3, 53, x), (3, 54, y)]))
            }
        }
        result.append(packet([(1, 330, 0), (3, 47, 0), (3, 57, -1)]))
        return result
    }
}

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ScreenFrame {
    static let stride = 960 * 4
    static let count = stride * Pixel.height
    let image: CGImage
    let host: String
    let digest: String

    init(pixels: Data, host: String) throws {
        guard pixels.count == Self.count,
              pixels.withUnsafeBytes({ (raw: UnsafeRawBufferPointer) in
                  for i in Swift.stride(from: 3, to: raw.count, by: 4) where raw[i] != 255 { return false }
                  return true
              }),
              let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: Pixel.width, height: Pixel.height, bitsPerComponent: 8,
                                  bitsPerPixel: 32, bytesPerRow: Self.stride,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.union(
                                    CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw Failure("The Move returned an incomplete or unfamiliar display.") }
        self.image = image
        self.host = host
        digest = SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined()
    }

    func png() -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return Data() }
        CGImageDestinationAddImage(writer, image, nil)
        return CGImageDestinationFinalize(writer) ? data as Data : Data()
    }
}

/// Used only on the session's serial I/O queue. Never replay a failed command.
final class MoveDevice {
    private var channel: Channel?

    func close() {
        channel = nil
    }

    static func validHost(_ host: String) -> Bool {
        guard host.utf8.count <= 255, let first = host.utf8.first, first != 45 else { return false }
        return host.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || "-_.@:".utf8.contains($0) }
    }

    // One request at a time, no streaming backlog. Only data fields travel on
    // stdin. Recheck the mapping on every request; xochitl can restart.
    private static let script = #"""
    set -euf
    set -o pipefail
    [ "$(awk 'NR==1 {print $1}' /etc/hwrevision)" = chiappa ] || exit 10
    grep -Fqx 'IMG_VERSION="3.29.1.0"' /etc/os-release || exit 10
    locate() {
        pid=$(pidof xochitl) || exit 11
        starts=$(awk '
            { split($1, a, "-") }
            NF == 5 && $2 == "rw-p" && a[1] == end { print a[1] }
            { end = ($6 == "/dev/dri/card0" ? a[2] : "") }
        ' /proc/$pid/maps) || exit 11
        for start in $starts; do
            addr=$((0x$start))
            header=$(dd if=/proc/$pid/mem bs=16 skip=$((addr/16)) count=1 2>/dev/null | base64) || continue
            [ "$header" = AAAAAAAAAADyb2MAAAAAAA== ] && return 0
        done
        exit 11
    }
    pixels() {
        dd if=/proc/$pid/mem bs=65536 iflag=skip_bytes,count_bytes skip=$((addr+16)) count=\#(ScreenFrame.count) 2>/dev/null
    }
    if command -v openssl >/dev/null; then
        digest() { pixels | openssl dgst -sha256 -r | cut -d ' ' -f 1; }
    else
        digest() { pixels | sha256sum | cut -d ' ' -f 1; }
    fi
    touch_ready() {
        [ "$(uname -m)" = aarch64 ] &&
        [ "$(cat /sys/class/input/event3/device/name)" = 'Elan touch input' ] &&
        [ -c /dev/input/event3 ] && command -v usleep >/dev/null &&
        evtest --query /dev/input/event3 EV_KEY BTN_TOUCH
    }
    contact() (
        exec 3>/dev/input/event3
        trap 'printf "%s" "$lift" | base64 -d >&3' EXIT
        trap 'exit 14' HUP INT TERM
        for packet in $moves; do
            printf '%s' "$packet" | base64 -d >&3
            usleep "$delay"
        done
    )
    while read -r action expected lift moves; do
        locate
        case "$action" in
            view)
                if [ "$expected" != - ] && [ "$(digest)" = "$expected" ]; then
                    printf SAME
                else
                    printf PAGE
                    pixels
                    printf DONE
                fi ;;
            tap|swipe)
                if [ "$(digest)" != "$expected" ]; then printf STAL; continue; fi
                if ! touch_ready; then printf BUSY; continue; fi
                if [ "$action" = tap ]; then delay=65000; else delay=17000; fi
                contact
                printf SENT ;;
            *) exit 14 ;;
        esac
    done
    """#

    private final class Channel {
        let host: String
        let process = Process()
        let input = Pipe(), output = Pipe()

        init(host: String) throws {
            guard validHost(host) else { throw Failure("Use a single SSH alias or user@host.") }
            self.host = host
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = ["-TC", "-oStdinNull=no", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
                                 "-oConnectTimeout=3", "-oClearAllForwardings=yes", "-oForwardAgent=no",
                                 "-oForwardX11=no", "--", host, script]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
        }

        deinit {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }

        func request<T>(_ line: String, read: (FileHandle) throws -> T) throws -> T {
            let deadline = DispatchWorkItem { [process] in if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 7, execute: deadline)
            defer { deadline.cancel() }
            do {
                try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
                return try read(output.fileHandleForReading)
            } catch {
                if !process.isRunning {
                    switch process.terminationStatus {
                    case 10: throw Failure("This build requires a Paper Pro Move on firmware 3.29.1.0.")
                    case 11: throw Failure("Could not locate the Move display. Wake the tablet and reconnect.")
                    default: throw Failure("Check Wi-Fi or USB, the SSH alias, trusted key and tablet power.")
                    }
                }
                throw error
            }
        }
    }

    // SSH can split even a four-byte marker across reads.
    private static func readExactly(_ count: Int, from input: FileHandle) throws -> Data {
        var bytes = Data(count: count)
        try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < count {
                let n = Darwin.read(input.fileDescriptor, buffer.baseAddress! + offset, count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure("The connection to the Move ended.") }
                offset += n
            }
        }
        return bytes
    }

    private static func marker(_ input: FileHandle) throws -> String {
        String(decoding: try readExactly(4, from: input), as: UTF8.self)
    }

    static func readFrame(from input: FileHandle, host: String, previous: ScreenFrame?) throws -> ScreenFrame {
        switch try marker(input) {
        case "SAME":
            guard let previous, previous.host == host else { throw Failure("Missing previous Move frame.") }
            return previous
        case "PAGE":
            let bytes = try readExactly(ScreenFrame.count, from: input)
            guard try marker(input) == "DONE" else { throw Failure("Invalid Move frame boundary.") }
            return try ScreenFrame(pixels: bytes, host: host)
        default: throw Failure("Unexpected SSH output. Check the host alias.")
        }
    }

    func capture(host: String, previous: ScreenFrame?) throws -> ScreenFrame {
        let active: Channel
        if let channel, channel.host == host {
            active = channel
        } else {
            active = try Channel(host: host)
            channel = active
        }
        let digest = previous.flatMap { $0.host == host ? $0.digest : nil } ?? "-"
        do {
            return try active.request("view \(digest)") {
                try Self.readFrame(from: $0, host: host, previous: previous)
            }
        } catch {
            close()
            throw error
        }
    }

    func send(_ touch: Touch, on frame: ScreenFrame) throws {
        guard let channel, channel.host == frame.host else { throw Failure("Reconnect before sending a gesture.") }
        let packets = touch.packets
        let moves = packets.dropLast().map { $0.base64EncodedString() }.joined(separator: " ")
        let action = touch.end == nil ? "tap" : "swipe"
        let request = "\(action) \(frame.digest) \(packets.last!.base64EncodedString()) \(moves)"
        let reply: String
        do {
            reply = try channel.request(request, read: Self.marker)
        } catch {
            close()
            throw error
        }
        switch reply {
        case "SENT": return
        case "STAL": throw Failure("Screen changed. Look again before sending a gesture.")
        case "BUSY": throw Failure("Touch unavailable or a finger is on the screen.")
        default:
            close()
            throw Failure("Could not confirm the gesture. Check the tablet.")
        }
    }
}
