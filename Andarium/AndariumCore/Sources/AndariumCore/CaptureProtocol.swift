// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The capture stream with the guest's SurfaceFlinger on vsock 5566: while a
/// guest capture (a screenshot, a screen recording, a mirroring display) shows
/// a region the host draws under the guest's display, or the whole display,
/// SurfaceFlinger asks for the host's picture of it and composites the picture
/// where the screen shows it. Every field is a little-endian UInt32.
///
/// - The guest sends its hello as the host connects (`KCG1`, version, flags);
///   the host answers with its own (`KCH1`), and requests follow.
/// - A request (`KCRQ`, 32 bytes): its id, the kind (1 a region, 2 what the
///   host draws over the display), the region's id (0 for the top), the
///   picture's size, and the display's size in its own pixels.
/// - A reply (`KCRP`, 16 bytes): the request's id, the status (0 a picture,
///   1 nothing there, 2 the host cannot draw now) and the tile count, at most
///   8 and none unless a picture. Each tile is its x, y, width and height in
///   the picture, then width × height × 4 bytes of RGBA, premultiplied, rows
///   top to bottom. A region's picture is one tile covering it.
public enum CaptureProtocol {
    public static let port: UInt32 = 5566
    public static let version: UInt32 = 1
    public static let guestHelloMagic: UInt32 = 0x3147_434B
    public static let hostHelloMagic: UInt32 = 0x3148_434B
    public static let requestMagic: UInt32 = 0x5152_434B
    public static let replyMagic: UInt32 = 0x5052_434B
    public static let helloSize = 12
    public static let requestSize = 32
    public static let maximumSide = 8192
    public static let maximumTiles = 8
    public static let maximumReplyBytes = 64 << 20

    public enum Kind: Hashable, Sendable {
        /// The region the guest names by this id.
        case region(UInt32)
        /// What the host draws over the whole display.
        case top
    }

    public struct Request: Equatable, Sendable {
        public var id: UInt32
        public var kind: Kind
        /// The picture's size in pixels.
        public var width: Int
        public var height: Int
        /// The guest display's size in its own pixels, which a top picture
        /// covers scaled to `width` × `height`.
        public var displayWidth: Int
        public var displayHeight: Int

        public init(id: UInt32, kind: Kind, width: Int, height: Int, displayWidth: Int, displayHeight: Int) {
            self.id = id
            self.kind = kind
            self.width = width
            self.height = height
            self.displayWidth = displayWidth
            self.displayHeight = displayHeight
        }
    }

    /// A part of a picture: where it lies in the picture, and its RGBA bytes,
    /// premultiplied, `width * height * 4` of them.
    public struct Tile: Equatable, Sendable {
        public var x: Int
        public var y: Int
        public var width: Int
        public var height: Int
        public var pixels: Data

        public init(x: Int, y: Int, width: Int, height: Int, pixels: Data) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.pixels = pixels
        }
    }

    public enum Answer: Equatable, Sendable {
        case picture([Tile])
        /// Nothing there: no view for the region, nothing over the display.
        case none
        /// The host cannot draw now.
        case unavailable
    }

    /// The guest's version from its hello; nil for anything else.
    public static func guestVersion(_ bytes: [UInt8]) -> UInt32? {
        guard bytes.count == helloSize, word(bytes, 0) == guestHelloMagic else { return nil }
        let version = word(bytes, 4)
        return version >= 1 ? version : nil
    }

    public static func hostHello() -> Data {
        var data = Data()
        for value in [hostHelloMagic, version, 0] { append(value, to: &data) }
        return data
    }

    /// The request in `bytes`; nil when they are not one this host takes: a
    /// wrong magic, an unknown kind, or a size of nothing or beyond
    /// `maximumSide`.
    public static func request(_ bytes: [UInt8]) -> Request? {
        guard bytes.count == requestSize, word(bytes, 0) == requestMagic else { return nil }
        let kind: Kind
        switch word(bytes, 8) {
        case 1: kind = .region(word(bytes, 12))
        case 2: kind = .top
        default: return nil
        }
        let sides = (16..<32).striding(by: 4).map { Int(word(bytes, $0)) }
        guard sides[0] >= 1, sides[1] >= 1, sides.allSatisfy({ $0 <= maximumSide }) else { return nil }
        return Request(id: word(bytes, 4), kind: kind, width: sides[0], height: sides[1],
                       displayWidth: sides[2], displayHeight: sides[3])
    }

    /// The bytes of the reply to `request`. Tiles that do not fit the
    /// picture, whose bytes do not match their size, or beyond the limits
    /// make it a reply that there is nothing; a picture without tiles is
    /// that too.
    public static func reply(to request: Request, _ answer: Answer) -> Data {
        var status: UInt32
        var tiles: [Tile] = []
        switch answer {
        case let .picture(given):
            let total = given.reduce(0) { $0 + $1.pixels.count }
            let fits = !given.isEmpty && given.count <= maximumTiles && total <= maximumReplyBytes
                && given.allSatisfy { fits($0, request) }
            status = fits ? 0 : 1
            if fits { tiles = given }
        case .none:
            status = 1
        case .unavailable:
            status = 2
        }
        var data = Data(capacity: 16 + tiles.reduce(0) { $0 + 16 + $1.pixels.count })
        for value in [replyMagic, request.id, status, UInt32(tiles.count)] { append(value, to: &data) }
        for tile in tiles {
            for value in [tile.x, tile.y, tile.width, tile.height] { append(UInt32(value), to: &data) }
            data.append(tile.pixels)
        }
        return data
    }

    private static func fits(_ tile: Tile, _ request: Request) -> Bool {
        tile.width > 0 && tile.height > 0 && tile.x >= 0 && tile.y >= 0
            && tile.x + tile.width <= request.width && tile.y + tile.height <= request.height
            && tile.pixels.count == tile.width * tile.height * 4
    }

    private static func word(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16
            | UInt32(bytes[offset + 3]) << 24
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
}

private extension Range where Bound == Int {
    func striding(by step: Int) -> StrideTo<Int> { Swift.stride(from: lowerBound, to: upperBound, by: step) }
}
