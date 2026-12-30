import AppKit

@main
struct MoveTests {
    static func main() throws {
        // The panel is cropped, so the right edge is 953, not 959.
        let size = CGSize(width: 477, height: 848)
        precondition(Pixel.at(.zero, in: size) == Pixel(0, 0))
        precondition(Pixel.at(CGPoint(x: 476.9, y: 847.9), in: size) == Pixel(953, 1695))
        precondition(Pixel.at(CGPoint(x: 477, y: 1), in: size) == nil)
        precondition(Pixel(-1, 0) == nil && Pixel(0, 1696) == nil)
        let first = Pixel(0, 0)!, last = Pixel(953, 1695)!
        precondition(last.touchX == 1248 && last.touchY == 2208)
        let swipe = Touch(start: last, end: first)
        let packets = swipe.packets
        precondition(packets.allSatisfy { $0.count.isMultiple(of: 24) })
        func value(_ packet: Data, code: UInt16) -> Int32? {
            packet.withUnsafeBytes { raw in
                for offset in stride(from: 0, to: raw.count, by: 24) {
                    if raw.loadUnaligned(fromByteOffset: offset + 18, as: UInt16.self) == code {
                        return raw.loadUnaligned(fromByteOffset: offset + 20, as: Int32.self)
                    }
                }
                return nil
            }
        }
        let xs = packets.compactMap { value($0, code: 53) }
        precondition(xs.first == 1248 && xs.last == 0 && xs == xs.sorted(by: >))
        precondition(value(packets.last!, code: 57) == -1 && value(packets.last!, code: 330) == 0)
        let tap = Touch(start: first, end: nil).packets
        precondition(tap.count == 2 && value(tap.first!, code: 330) == 1 && value(tap.last!, code: 57) == -1)
        precondition(MoveDevice.validHost("rm-move-wifi") && MoveDevice.validHost("root@192.0.2.1"))
        for bad in ["", "-oProxyCommand=bad", "alias;pwd", "rm\n", "foo bar"] {
            precondition(!MoveDevice.validHost(bad))
        }
        var pixels = Data(repeating: 255, count: ScreenFrame.count)
        pixels[0] = 0; pixels[1] = 0
        let live = try ScreenFrame(pixels: pixels, host: "example")
        let image = NSBitmapImageRep(data: live.png())!
        precondition(image.pixelsWide == 954 && image.pixelsHigh == 1696)
        let red = image.colorAt(x: 0, y: 0)!.usingColorSpace(.sRGB)!
        precondition(red.redComponent > 0.99 && red.blueComponent < 0.01)
        // A repeat reuses the last verified frame, never another tablet's pixels.
        let stream = Pipe()
        try stream.fileHandleForWriting.write(contentsOf: Data("SAMESAMEPAGEshort".utf8))
        try stream.fileHandleForWriting.close()
        let input = stream.fileHandleForReading
        let repeated = try MoveDevice.readFrame(from: input, host: "example", previous: live)
        precondition(repeated.image === live.image)
        precondition((try? MoveDevice.readFrame(from: input, host: "other", previous: live)) == nil)
        precondition((try? MoveDevice.readFrame(from: input, host: "example", previous: live)) == nil)
        precondition((try? MoveDevice.readFrame(from: input, host: "example", previous: nil)) == nil)
        pixels[3] = 0
        precondition((try? ScreenFrame(pixels: pixels, host: "example")) == nil)
        precondition((try? ScreenFrame(pixels: Data(), host: "example")) == nil)
        print("PASS: panel geometry, touchscreen packets, input bounds, frame validation and RGB output")
    }
}
