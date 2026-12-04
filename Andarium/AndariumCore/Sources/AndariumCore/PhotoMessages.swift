// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What the guest asks of the device's photo picker and of the files the
/// device lends it (`photos.*` with a `req` number).
public enum PhotoRequest: Equatable, Sendable {
    case read(handle: Int, offset: Int, length: Int)
    case close(handle: Int)
    /// The person picks photos or videos in the device's own picker, at most
    /// `maximum` (0: any number); answered with `picked`.
    case pick(maximum: Int, filter: PhotoPickFilter)
}

/// What the device's picker offers.
public enum PhotoPickFilter: String, Equatable, Sendable {
    case images, videos, any
}

/// A file the person picked, lent to the guest under `handle`.
public struct PickedPhoto: Equatable, Sendable {
    public var handle: Int
    public var size: Int
    public var mime: String
    public var name: String

    public init(handle: Int, size: Int, mime: String, name: String) {
        self.handle = handle
        self.size = size
        self.mime = mime
        self.name = name
    }
}

/// The device's answer to a `PhotoRequest` or a camera capture, sent as
/// `photos.reply`.
public enum PhotoReply: Equatable, Sendable {
    /// A photo the camera took.
    case photo(jpeg: Data)
    /// A video the camera recorded, lent to the guest under `handle`.
    case video(handle: Int, size: Int, mime: String)
    /// What the person picked, in order; none when they cancelled.
    case picked([PickedPhoto])
    case data(Data)
    case error(String)
}
