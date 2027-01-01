// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import PhotosUI
import SwiftUI
import UIKit

/// What Home asks the system to show over it: the widget gallery, a question
/// before something leaves Home, and the photos for its background.
final class LauncherHomeSheets: NSObject {
    private let model: LauncherHomeModel
    private unowned let view: UIView
    private weak var gallery: UIViewController?

    init(model: LauncherHomeModel, view: UIView) {
        self.model = model
        self.view = view
        super.init()
        model.pickerChanged = { [weak self] open in self?.showGallery(open) }
        model.confirm = { [weak self] in self?.ask($0) }
        model.pickPhoto = { [weak self] in self?.pickPhoto() }
    }

    private func present(_ controller: UIViewController) -> Bool {
        guard var top = view.window?.rootViewController else { return false }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        top.present(controller, animated: true)
        return true
    }

    private func showGallery(_ open: Bool) {
        guard open else {
            gallery?.presentingViewController?.dismiss(animated: true)
            gallery = nil
            return
        }
        let sheet = UIHostingController(rootView: LauncherWidgetGallery(model: model))
        sheet.modalPresentationStyle = .formSheet
        sheet.sheetPresentationController?.prefersGrabberVisible = true
        sheet.presentationController?.delegate = self
        gallery = sheet
        if !present(sheet) { model.picker = nil }
    }

    private func ask(_ question: LauncherConfirmation) {
        let alert = UIAlertController(title: question.title, message: question.message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: question.button, style: question.destroys ? .destructive : .default) { _ in
            question.perform()
        })
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        _ = present(alert)
    }

    private func pickPhoto() {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        _ = present(picker)
    }
}

extension LauncherHomeSheets: UIAdaptivePresentationControllerDelegate {
    /// Pulled down by a finger.
    func presentationControllerDidDismiss(_ controller: UIPresentationController) {
        gallery = nil
        model.picker = nil
    }
}

extension LauncherHomeSheets: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let item = results.first?.itemProvider else { return }
        let store = model.wallpapers
        item.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
            guard let data else { return }
            Task { await store.choose(data) }
        }
    }
}
