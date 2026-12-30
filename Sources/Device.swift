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

    static func at(_ point: CGPoint, in size: CGSize) -> Pixel? {
        guard point.x >= 0, point.y >= 0, point.x < size.width, point.y < size.height else { return nil }
        return Pixel(Int(point.x * CGFloat(width) / size.width), Int(point.y * CGFloat(height) / size.height))
    }

    // Elan touch reports inclusive axis maxima; it does not use display pixels.
    var touchX: Int { (x * 1248 + (Self.width - 1) / 2) / (Self.width - 1) }
    var touchY: Int { (y * 2208 + (Self.height - 1) / 2) / (Self.height - 1) }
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

enum MoveDevice {
    static func validHost(_ host: String) -> Bool {
        guard host.utf8.count <= 255, let first = host.utf8.first, first != 45 else { return false }
        return host.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || "-_.@:".utf8.contains($0) }
    }

    // Known layout on chiappa only. Check the allocation header beside the DRM
    // mappings before reading the exact surface, without caching process addresses.
    private static let display = #"""
    set -eu
    [ "$(awk 'NR==1 {print $1}' /etc/hwrevision)" = chiappa ] || exit 10
    grep -Fqx 'IMG_VERSION="3.29.1.0"' /etc/os-release || exit 10
    pid=$(pidof xochitl) || exit 11
    starts=$(awk '
        { split($1, a, "-") }
        NF == 5 && $2 == "rw-p" && a[1] == end { print a[1] }
        { end = ($6 == "/dev/dri/card0" ? a[2] : "") }
    ' /proc/$pid/maps) || exit 11
    pixels() {
        dd if=/proc/$pid/mem bs=65536 iflag=skip_bytes,count_bytes skip=$((addr+16)) count=\#(ScreenFrame.count) 2>/dev/null
    }
    for start in $starts; do
        addr=$((0x$start))
        header=$(dd if=/proc/$pid/mem bs=16 skip=$((addr/16)) count=1 2>/dev/null | base64)
        [ "$header" = AAAAAAAAAADyb2MAAAAAAA== ] || continue
    """#

    private static func run(_ script: String, on host: String, limit: Int) throws -> Data {
        guard validHost(host) else { throw Failure("Use a single SSH alias or user@host.") }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-nTC", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oConnectTimeout=3",
                             "-oClearAllForwardings=yes", "-oForwardAgent=no", "-oForwardX11=no", "--", host, script]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 7, execute: deadline)
        defer { deadline.cancel(); try? pipe.fileHandleForReading.close() }
        var data = Data()
        data.reserveCapacity(limit)
        while let part = try pipe.fileHandleForReading.read(upToCount: min(131072, limit + 1 - data.count)), !part.isEmpty {
            data.append(part)
            if data.count > limit {
                process.terminate()
                throw Failure("Unexpected SSH output. Check the host alias.")
            }
        }
        process.waitUntilExit()
        switch process.terminationStatus {
        case 0: return data
        case 10: throw Failure("This build requires a Paper Pro Move on firmware 3.29.1.0.")
        case 11: throw Failure("Could not locate the Move display. Wake the tablet and reconnect.")
        case 12: throw Failure("Screen changed. Look again before sending a gesture.")
        case 13: throw Failure("Touch unavailable or a finger is on the screen.")
        default: throw Failure("Check Wi-Fi or USB, the SSH alias, trusted key and tablet power.")
        }
    }

    static func capture(host: String) throws -> ScreenFrame {
        let bytes = try run(display + "\n    pixels\n    exit 0\ndone\nexit 11", on: host, limit: ScreenFrame.count)
        return try ScreenFrame(pixels: bytes, host: host)
    }

    static func send(_ touch: Touch, on frame: ScreenFrame) throws {
        let packets = touch.packets
        func emit(_ data: Data) -> String { "printf '%s' '\(data.base64EncodedString())' | base64 -d >&3" }
        let delay = touch.end == nil ? 65000 : 17000
        let moves = packets.dropLast().map { "\(emit($0))\n    usleep \(delay)" }.joined(separator: "\n    ")
        // Compare on the tablet, not just against a potentially stale Mac preview.
        // One shell owns the contact through release, including SSH hangups.
        let action = #"""
            [ "$(uname -m)" = aarch64 ] || exit 13
            [ "$(cat /sys/class/input/event3/device/name)" = 'Elan touch input' ] || exit 13
            [ -c /dev/input/event3 ] && command -v usleep >/dev/null || exit 13
            [ "$(pixels | sha256sum | cut -d ' ' -f 1)" = '\#(frame.digest)' ] || exit 12
            evtest --query /dev/input/event3 EV_KEY BTN_TOUCH || exit 13
            exec 3>/dev/input/event3
            lift() { \#(emit(packets.last!)); }
            trap lift EXIT
            trap 'exit 14' HUP INT TERM
            \#(moves)
            exit 0
        done
        exit 11
        """#
        _ = try run(display + "\n" + action, on: frame.host, limit: 0)
    }
}
