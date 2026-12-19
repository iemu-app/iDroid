// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

/// Set Up refused over files that are already there, in the Simulator preview
/// (`-screen specs -setUpRefusal incompleteStorage`): the alert that follows
/// Home's Start before a virtual machine exists, and its hand-off to the Erase
/// confirmation. An alert that was dropped for the next would leave the model
/// holding a refusal with nothing on the screen.
final class IncompleteStorageUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ refusal: String = "incompleteStorage") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = previewTestLanguage + ["-screen", "specs", "-setUpRefusal", refusal]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20), "Home did not open")
        return app
    }

    /// Start, which sets the virtual machine up before it starts.
    @MainActor
    private func create(in app: XCUIApplication) {
        let start = app.buttons["home-start"].firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 20), "no Start on Home")
        start.tap()
    }

    @MainActor
    func testTheRefusalAlertShowsAfterStart() {
        let app = launch()
        create(in: app)
        let alert = app.alerts["Virtual Machine Settings Missing"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "no alert after Start")
        XCTAssertTrue(alert.buttons["Repair"].exists)
        XCTAssertTrue(alert.buttons["Erase Virtual Machine"].exists)
        XCTAssertTrue(alert.buttons["Not Now"].exists)
        alert.buttons["Not Now"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 10), "the alert stays after Not Now")
    }

    @MainActor
    func testEraseGivesWayToTheConfirmation() {
        let app = launch()
        create(in: app)
        let alert = app.alerts["Virtual Machine Settings Missing"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "no alert after Start")
        alert.buttons["Erase Virtual Machine"].tap()
        let confirmation = app.alerts["Erase virtual machine?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10), "Erase did not ask to be confirmed")
        XCTAssertFalse(alert.exists, "the refusal alert stays beside the confirmation")
        XCTAssertTrue(confirmation.buttons["Erase virtual machine"].exists)
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 10), "the confirmation stays after Cancel")
        XCTAssertFalse(alert.exists, "Cancel brought the refusal alert back")
    }
}
