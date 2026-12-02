// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// The words of Android's rescue (`RunEnd.rescuePrompt`): after boots that
/// failed, Android asks whether to try again or to erase its data.
enum RescueWords {
    static let title = String(localized: "Android could not start")
    static let message = String(
        localized: "Android stopped several times while starting. Try again with its data as it is, or erase Android’s apps and data to start it afresh.")
    static let erase = String(localized: "Erase Data")
    static let erasing = String(localized: "Erasing Android’s data")
    static let erasingDetail = String(localized: "Deleting Android’s apps and data. Android then starts as it did the first time.")

    /// The title of the alert that says an answer could not be carried out.
    static func failed(_ answer: RescueAnswer) -> String {
        switch answer {
        case .tryAgain: String(localized: "The virtual machine could not start")
        case .erase: String(localized: "Android’s data could not be erased")
        }
    }
}

/// Home's question for Android's rescue. Try Again is the default; Cancel
/// leaves the question for the next start, which asks again.
private struct RescueAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var model = model
        content.alert(RescueWords.title, isPresented: $model.rescuePrompt) {
            Button("Try Again") { model.answerRescuePrompt(.tryAgain) }
                .keyboardShortcut(.defaultAction)
            Button(RescueWords.erase, role: .destructive) { model.answerRescuePrompt(.erase) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(RescueWords.message.keepingTogether)
        }
    }
}

extension View {
    func rescuePromptAlert() -> some View {
        modifier(RescueAlert())
    }
}
