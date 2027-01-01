import XCTest

@MainActor
final class LayoutAuditTests: XCTestCase {
    private var app: XCUIApplication!

    @MainActor override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--demo", "--reset-demo"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Journals"].waitForExistence(timeout: 10))
    }

    func testJournalRegisterAndDetailScreens() throws {
        capture("01 Journals")
        tap("New Journal")
        capture("02 New Journal")
        tapPrefix("Currency")
        capture("03 Currency Catalog")
        back("Currency")
        tap("Cancel")
        openJournal()
        capture("04 Journal")
        tapPrefix("Assets")
        tap("Expenses")
        capture("05 Expanded Accounts")
        tap("All")
        capture("06 Register")
        tap("Show Chart")
        capture("07 Cash Flow Chart")
        app.buttons["Monthly Summary"].firstMatch.tap()
        capture("08 Monthly Summary")
        let groceries = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Groceries")).firstMatch
        XCTAssertTrue(groceries.waitForExistence(timeout: 5), "The asynchronous monthly projection should publish its categories")
        groceries.tap()
        XCTAssertTrue(app.navigationBars["Groceries"].waitForExistence(timeout: 5))
        let rowPredicate = NSPredicate(format: "identifier BEGINSWITH %@", "register-row-")
        // The presenting register remains in the accessibility tree behind the
        // summary sheet. Count all rows in the active collection, including any
        // offscreen results, rather than rows from both navigation surfaces.
        let registers = app.collectionViews.containing(rowPredicate)
        let registerVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            registers.allElementsBoundByIndex.contains { $0.isHittable }
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [registerVisible], timeout: 5), .completed)
        let visibleRegister = try XCTUnwrap(registers.allElementsBoundByIndex.first { $0.isHittable })
        let monthlyRows = visibleRegister.buttons.matching(rowPredicate)
        XCTAssertTrue(monthlyRows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(monthlyRows.count, 1, "The selected category should show only this month's matching transaction")
        XCTAssertTrue(monthlyRows.firstMatch.label.contains("Weekly groceries"))
        app.navigationBars["Groceries"].buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons["Done"].tap()
        tap("Hide Chart")
        tapPrefix("Weekly groceries")
        capture("09 Transaction Details")
        app.swipeUp()
        capture("10 Transaction Receipt")
    }

    func testTransactionAndPickerScreens() throws {
        openJournal()
        tap("New Transaction"); tap("Expense"); app.chooseTemplateAccount()
        capture("11 New Transaction")
        tap("transaction-date-toggle")
        let datePicker = app.descendants(matching: .any).matching(identifier: "transaction-date-picker").firstMatch
        XCTAssertTrue(datePicker.waitForExistence(timeout: 5), "Date should expand inline")
        XCTAssertTrue(app.pickerWheels.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["New Transaction"].exists, "Opening Date should keep the transaction editor visible")
        let keyboardHidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [keyboardHidden], timeout: 5), .completed)
        capture("12 Inline Transaction Date")
        let selectedDate = try XCTUnwrap(app.buttons["transaction-date-toggle"].value as? String)
        XCTAssertFalse(selectedDate.isEmpty)
        tap("transaction-date-toggle")
        let pickerHidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: datePicker)
        XCTAssertEqual(XCTWaiter.wait(for: [pickerHidden], timeout: 5), .completed, "A second tap should collapse Date")
        XCTAssertEqual(app.buttons["transaction-date-toggle"].value as? String, selectedDate, "Collapsing Date should preserve its value")
        tapPrefix("Repeat,")
        capture("13 Repeat")
        tap("Custom")
        capture("14 Custom Repeat")
        back("Custom Repeat")
        tap("Every Month")
        tapPrefix("End Repeat")
        capture("15 End Repeat")
        tap("On Date")
        capture("16 End Date")
        tap("After")
        capture("17 Occurrence Count")
        back("End Repeat")
        tap("Checking")
        capture("18 Selected Account")
        tap("New Account")
        capture("19 New Account")
        tapPrefix("Group In")
        capture("20 Account Group")
        back("Group In")
        tapPrefix("Currency")
        capture("21 Account Currency")
        back("Currency")
        app.swipeUp()
        capture("22 Account Colors")
        tap("Cancel")
        back("Choose Account")
        app.swipeUp()
        tap("Add Attachment")
        capture("23 Receipt Actions")
    }

    func testScheduledJournalPickerAndPausedDropboxCopies() throws {
        app.terminate()
        app.launchEnvironment["FINANCES_TEST_BACKUPS"] = """
        {"next":"2027-01-02T09:00:00Z","status":"complete","schedule":{"revision":"one","excludedIDs":["travel"]},
         "items":[{"id":"latest","createdAt":"2026-12-26T09:00:00Z","manifestHash":"mock","transactions":5,
            "receipts":1,"bytes":200,"journalOptions":[
            {"id":"personal","name":"Personal","manifestHash":"p","transactions":4,"receipts":1,"bytes":150},
            {"id":"travel","name":"Travel","manifestHash":"t","transactions":1,"receipts":0,"bytes":50}]}]}
        """
        app.launchEnvironment["FINANCES_TEST_DROPBOX"] = """
        {"version":"one","busy":false,"email":"owner@example.org","targets":[{"id":"travel","folder":"/Travel"}]}
        """
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 10))
        tap("Settings")
        tap("Backup")
        tap("Scheduled Backups")
        tap("backup-selection")
        let personal = app.switches["backup-include-personal"]
        XCTAssertTrue(personal.waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["backup-include-travel"].value as? String, "0")
        personal.tap()
        let warning = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Keep at least one journal selected."))
        XCTAssertTrue(warning.firstMatch.waitForExistence(timeout: 5))
        let save = app.navigationBars["Journals to Back Up"].buttons["Save"]
        XCTAssertFalse(save.isEnabled)
        app.switches["backup-include-travel"].tap()
        XCTAssertTrue(save.isEnabled)
        tap("Cancel")
        tap("backup-dropbox")
        let paused = app.textFields["dropbox-folder-travel"]
        XCTAssertTrue(paused.waitForExistence(timeout: 5))
        XCTAssertFalse(paused.isEnabled)
        XCTAssertEqual(paused.value as? String, "/Travel")
        XCTAssertTrue(app.textFields["dropbox-folder-personal"].isEnabled)
        tap("Disconnect Dropbox")
        let confirmation = app.alerts["Disconnect Dropbox?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(paused.exists)
    }

    func testScheduledBackupSelection() throws {
        let personal: [String: Any] = ["id": "personal", "name": "Personal", "manifestHash": "mock", "transactions": 148, "receipts": 32, "bytes": 17_000_000]
        let travel: [String: Any] = ["id": "travel", "name": "Travel", "manifestHash": "mock", "transactions": 80, "receipts": 9, "bytes": 8_000_000]
        let items: [[String: Any]] = [26, 19, 12, 5].map { day in
            ["id": String(day), "createdAt": "2026-12-\(String(format: "%02d", day))T23:34:00.000Z",
             "manifestHash": "mock", "transactions": 228, "receipts": 41, "bytes": 25_000_000,
             "journalOptions": day == 5 ? [personal] : [personal, travel]]
        }
        let json = try JSONSerialization.data(withJSONObject: [
            "next": "2027-01-02T09:00:00Z", "status": "complete", "items": items
        ])
        app.terminate()
        app.launchEnvironment["FINANCES_TEST_BACKUPS"] = String(decoding: json, as: UTF8.self)
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 10))
        tap("Settings")
        tap("Backup")
        tap("Scheduled Backups")
        XCTAssertTrue(app.navigationBars["Scheduled Backups"].waitForExistence(timeout: 5))
        let latest = app.buttons["backup-row-26"]
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        XCTAssertTrue(latest.label.contains("228 transactions"))
        XCTAssertFalse(app.buttons["backup-row-5"].exists)
        capture("Scheduled backups")
        tap("backup-journal")
        capture("Journal choices")
        tap("Travel")
        XCTAssertTrue(latest.label.contains("80 transactions"))
        XCTAssertTrue(latest.label.contains("9 receipts"))
        capture("Travel backups")
        tap("backup-format")
        tap("Metadata Only")
        if !app.buttons["Show 1 More"].isHittable { app.swipeUp() }
        tap("Show 1 More")
        let unavailable = app.buttons["backup-row-5"]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertFalse(unavailable.isEnabled)
        if !app.buttons["Show Less"].isHittable { app.swipeUp() }
        tap("Show Less")
        XCTAssertFalse(unavailable.exists)

        let trash = app.buttons["backup-delete-26"]
        if !trash.isHittable { app.swipeDown() }
        tap("backup-delete-26")
        let confirmation = app.alerts["Delete Backup?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        XCTAssertTrue(confirmation.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "all journals")).firstMatch.exists)
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(latest.exists)
        tap("backup-delete-26")
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Delete"].tap()
        XCTAssertTrue(latest.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["backup-row-19"].exists)
    }

    func testSettingsScreens() throws {
        tap("Settings")
        capture("24 Settings")
        for (label, title, number) in [("iCloud Sync", "Cloud Sync", "25"), ("Security", "Security", "26"), ("Backup", "Backup", "27"), ("Finances for Mac", "Finances for Mac", "28"), ("Help", "Help", "29"), ("Display", "Display", "30")] {
            app.collectionViews.buttons[label].tap()
            capture("\(number) \(title)")
            if title == "Backup" || title == "Help" {
                app.swipeUp(); capture("\(number)b \(title) Lower")
            }
            back(title)
        }
        app.swipeUp()
        capture("31 Settings Data Management")
    }

    func testLongAccountLabelsKeepSelectionInsideCard() throws {
        openJournal()
        tap("New Transaction"); tap("Expense"); app.chooseTemplateAccount()
        tap("Checking"); tap("New Account")
        let name = "Household essentials and everyday grocery shopping"
        app.textFields["Name"].tap(); app.textFields["Name"].typeText(name)
        app.textFields["Description"].tap()
        app.textFields["Description"].typeText("Groceries, meal preparation, pantry supplies, and cooking ingredients for the whole household.")
        tap("Save")
        tapPrefix(name)
        tap(name)
        let check = app.images["account-selection-checkmark"]
        XCTAssertTrue(check.waitForExistence(timeout: 5))
        let cell = app.cells.containing(.image, identifier: "account-selection-checkmark").firstMatch
        XCTAssertTrue(cell.exists)
        XCTAssertGreaterThanOrEqual(cell.frame.maxX - check.frame.maxX, 16)
        capture("39 Long Selected Account")
    }

    func testCurrencyTemplateAndSearchScreens() throws {
        openJournal()
        tap("section-action-Currencies"); tap("New Currency")
        capture("32 New Currency")
        tap("Cancel")
        tap("section-action-Transactions"); tap("Templates")
        capture("33 Empty Templates")
        tap("New Template")
        capture("34 New Template")
        tap("Posting")
        capture("35 Template Postings")
        let name = app.textFields["Name"]
        name.tap(); name.typeText("Household shopping and supplies")
        tap("Save")
        capture("36 Saved Template")
        back("Templates")
        tap("Quick Search")
        capture("37 Quick Search")
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap(); search.typeText("groceries")
        capture("38 Search Results")
    }

    private func openJournal() {
        tapPrefix("Personal,")
        XCTAssertTrue(app.navigationBars["Personal"].waitForExistence(timeout: 5))
    }

    private func tap(_ name: String) {
        let button = app.buttons[name]
        XCTAssertTrue(button.waitForExistence(timeout: 5), name)
        button.tap()
    }

    private func tapPrefix(_ prefix: String) {
        let button = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5), prefix)
        button.tap()
    }

    private func back(_ title: String) {
        let bar = app.navigationBars[title]
        XCTAssertTrue(bar.waitForExistence(timeout: 5), title)
        bar.buttons.element(boundBy: 0).tap()
    }

    private func capture(_ name: String) {
        // Modal routes are presented after their action sheet dismisses. XCTest
        // can report idle between those two animations; capture the settled UI.
        Thread.sleep(forTimeInterval: 1.0)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
