// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import UIKit
import UniformTypeIdentifiers

/// The device's camera for the guest's photo and video requests
/// (`camera.capture`): a photo comes back as JPEG, a video as a file the
/// guest reads through `LentFiles`. A device without a
/// camera, a Mac's included, or the person cancelling, answers with an error.
@MainActor
final class CameraBridge: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    private let send: (HostServicesMessage) -> Void
    private let lend: (URL, Int) throws -> Int
    private var request: Int?
    private weak var picker: UIImagePickerController?

    init(send: @escaping (HostServicesMessage) -> Void, lend: @escaping (URL, Int) throws -> Int) {
        self.send = send
        self.lend = lend
    }

    func capture(_ request: Int, video: Bool, seconds: Int) {
        // On a Mac the picker's capture session raises an exception from
        // within AVFoundation, whatever camera the Mac has.
        guard self.request == nil, !ProcessInfo.processInfo.isiOSAppOnMac,
              UIImagePickerController.isSourceTypeAvailable(.camera),
              let top = BugReportSharing.topViewController()
        else {
            send(.photosReply(request: request, .error("no camera")))
            return
        }
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [video ? UTType.movie.identifier : UTType.image.identifier]
        if video {
            picker.cameraCaptureMode = .video
            if seconds > 0 { picker.videoMaximumDuration = TimeInterval(seconds) }
        }
        picker.delegate = self
        self.request = request
        self.picker = picker
        top.present(picker, animated: true)
        HostScreens.opened(picker, as: .camera)
    }

    /// The guest left before answering: close the camera, unanswered.
    func dismiss(_ request: Int) {
        guard self.request == request else { return }
        self.request = nil
        picker?.dismiss(animated: true)
        picker = nil
    }

    nonisolated func imagePickerController(
        _ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
    ) {
        let image = info[.originalImage] as? UIImage
        let movie = info[.mediaURL] as? URL
        MainActor.assumeIsolated {
            picker.dismiss(animated: true)
            guard let request else { return }
            self.request = nil
            if let movie {
                let url = FileManager.default.temporaryDirectory
                    .appending(path: "capture-\(UUID().uuidString).\(movie.pathExtension)", directoryHint: .notDirectory)
                do {
                    try FileManager.default.copyItem(at: movie, to: url)
                    let size = try lend(url, request)
                    let mime = UTType(filenameExtension: movie.pathExtension)?.preferredMIMEType ?? "video/quicktime"
                    send(.photosReply(request: request, .video(handle: request, size: size, mime: mime)))
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    send(.photosReply(request: request, .error(error.localizedDescription)))
                }
            } else if let jpeg = image?.jpegData(compressionQuality: 0.9) {
                send(.photosReply(request: request, .photo(jpeg: jpeg)))
            } else {
                send(.photosReply(request: request, .error("no photo")))
            }
        }
    }

    nonisolated func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        MainActor.assumeIsolated {
            picker.dismiss(animated: true)
            guard let request else { return }
            self.request = nil
            send(.photosReply(request: request, .error("cancelled")))
        }
    }
}
