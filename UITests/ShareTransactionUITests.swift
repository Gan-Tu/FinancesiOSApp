import XCTest

@MainActor
final class ShareTransactionUITests: XCTestCase {
    override func tearDown() async throws {
        XCUIApplication().terminate()
        try await super.tearDown()
    }

    func testJournalsTitleIsVisibleAndCompact() {
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "--reset-demo"]
        app.launch()
        let bar = app.navigationBars["Journals"]
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        let title = bar.staticTexts["Journals"].firstMatch
        XCTAssertTrue(title.exists)
        XCTAssertFalse(title.frame.isEmpty)
        XCTAssertLessThan(bar.frame.height, 100, "The root should not reserve an empty large-title region")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Visible compact Journals title"; shot.lifetime = .keepAlways; add(shot)
    }

    func testUnsavedImageShareOpensTransactionEditorAndCancelDoesNotSave() {
        let app = launchShare()
        let baseline = app.staticTexts["share-qa-transaction-count"].label
        openExtension(app)
        XCTAssertTrue(app.buttons["incoming-journal-picker"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["shared-transaction-amount-0"].exists)
        XCTAssertFalse(app.buttons["receipt-share-open-finances"].exists)
        XCTAssertFalse(app.buttons["receipt-share-save"].isEnabled)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Direct screenshot transaction editor"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["receipt-share-cancel"].tap()
        assertReturnedToHost(app)
        XCTAssertEqual(app.staticTexts["share-qa-transaction-count"].label, baseline)
    }

    func testUnsavedImageSaveDoesNotOpenAnotherShareMenuOrEditor() {
        let app = launchShare()
        let baseline = Int(app.staticTexts["share-qa-transaction-count"].label.split(separator: " ").first!)!
        openExtension(app)
        let amount = app.textFields["shared-transaction-amount-0"]
        XCTAssertTrue(amount.waitForExistence(timeout: 10))
        amount.tap(); amount.typeText("12.50")
        let save = app.buttons["receipt-share-save"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        assertReturnedToHost(app)
        let count = app.staticTexts["share-qa-transaction-count"]
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "\(baseline + 1) transactions"), object: count)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        XCTAssertFalse(app.navigationBars["New Transaction"].exists)
    }

    func testRefocusedNegativeAmountAcceptsSubtraction() {
        let app = launchShare()
        let baseline = Int(app.staticTexts["share-qa-transaction-count"].label.split(separator: " ").first!)!
        openExtension(app)
        let amount = app.textFields["shared-transaction-amount-0"]
        XCTAssertTrue(amount.waitForExistence(timeout: 10))
        amount.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        amount.typeText("24.99")
        XCTAssertEqual(amount.value as? String, "-24.99")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))

        amount.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.buttons["amount-key-−"].tap()
        amount.typeText("2")
        XCTAssertEqual(amount.value as? String, "-24.99-2")
        XCTAssertEqual(app.textFields["shared-transaction-amount-1"].value as? String, "26.99")
        app.buttons["receipt-share-save"].tap()
        assertReturnedToHost(app)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "\(baseline + 1) transactions"), object: app.staticTexts["share-qa-transaction-count"])
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
    }

    func testScreenshotShareCalculatorFollowsAmountFocusAndBalancesSignChanges() {
        let app = launchShare()
        openExtension(app)
        let first = app.textFields["shared-transaction-amount-0"]
        let second = app.textFields["shared-transaction-amount-1"]
        first.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        for symbol in ["±", "÷", "×", "−", "+", "="] {
            let key = app.buttons["amount-key-\(symbol)"]
            XCTAssertTrue(key.isHittable)
            XCTAssertGreaterThanOrEqual(key.frame.width, 44)
            XCTAssertGreaterThanOrEqual(key.frame.height, 44)
        }
        let sign = app.buttons["amount-key-±"]
        sign.tap()
        first.typeText("12")
        XCTAssertEqual(first.value as? String, "12", "The initial minus sign can be cleared")
        app.buttons["amount-key-×"].tap()
        sign.tap()
        XCTAssertEqual(first.value as? String, "12×", "An incomplete calculation must survive a sign tap")
        first.typeText("3")
        app.buttons["amount-key-="].tap()
        XCTAssertEqual(first.value as? String, "36.00")
        XCTAssertEqual(second.value as? String, "-36")

        second.tap()
        sign.tap()
        XCTAssertEqual(second.value as? String, "36.00")
        XCTAssertEqual(first.value as? String, "-36")
        app.buttons["amount-key-÷"].tap()
        second.typeText("4")
        app.buttons["amount-key-="].tap()
        XCTAssertEqual(second.value as? String, "9.00")
        XCTAssertEqual(first.value as? String, "-9")
        XCTAssertTrue(app.buttons["receipt-share-save"].isEnabled)

        app.buttons["Done"].tap()
        XCTAssertTrue(sign.waitForNonExistence(timeout: 5))
        app.textFields["Payee"].tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        XCTAssertFalse(sign.exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        app.buttons["receipt-share-cancel"].tap()
        assertReturnedToHost(app)
    }

    func testSwipeDeletesFocusedSplitPostingAndSavesRemainingAccounts() {
        let app = launchShare()
        let baseline = Int(app.staticTexts["share-qa-transaction-count"].label.split(separator: " ").first!)!
        openExtension(app)
        let amount = app.textFields["shared-transaction-amount-0"]
        amount.tap(); amount.typeText("12.50")
        app.buttons["Posting"].tap()
        let addedAmount = app.textFields["shared-transaction-amount-2"]
        XCTAssertTrue(addedAmount.waitForExistence(timeout: 5))
        addedAmount.tap(); addedAmount.typeText("7.25")
        app.buttons["shared-transaction-account-2"].swipeLeft()
        let delete = app.buttons["shared-transaction-delete-2"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Share posting swipe deletion"; shot.lifetime = .keepAlways; add(shot)
        delete.tap()
        XCTAssertTrue(addedAmount.waitForNonExistence(timeout: 5))
        XCTAssertEqual(amount.value as? String, "-12.50")
        XCTAssertEqual(app.textFields["shared-transaction-amount-1"].value as? String, "12.5")
        app.buttons["shared-transaction-account-1"].swipeLeft()
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "shared-transaction-delete-")).firstMatch.exists, "Keep the two required transaction accounts")
        replaceAmount("-20", in: amount)
        let otherAmount = app.textFields["shared-transaction-amount-1"]
        XCTAssertEqual(otherAmount.value as? String, "20", "Auto-balance must resume after deleting a split")
        replaceAmount("15", in: otherAmount)
        XCTAssertEqual(amount.value as? String, "-15", "Either remaining account can drive auto-balance")
        XCTAssertTrue(app.buttons["receipt-share-save"].isEnabled)
        app.buttons["receipt-share-save"].tap()
        assertReturnedToHost(app)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "\(baseline + 1) transactions"), object: app.staticTexts["share-qa-transaction-count"])
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
    }

    func testCompactAccountAmountAndCurrencyShareOneRow() {
        let app = launchShare()
        openExtension(app)
        let account = app.buttons["shared-transaction-account-0"]
        XCTAssertTrue(account.waitForExistence(timeout: 10))
        let amount = app.textFields["shared-transaction-amount-0"]
        let currency = app.buttons["shared-transaction-currency-0"]
        XCTAssertTrue(amount.exists); XCTAssertTrue(currency.exists)
        XCTAssertEqual(account.frame.midY, amount.frame.midY, accuracy: 3)
        XCTAssertEqual(currency.frame.midY, amount.frame.midY, accuracy: 3)
        XCTAssertLessThan(account.frame.maxX, amount.frame.maxX)
        XCTAssertLessThan(amount.frame.maxX, currency.frame.maxX)
        XCTAssertLessThan(currency.frame.width, 60)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Compact account amount currency share rows"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["receipt-share-cancel"].tap()
        assertReturnedToHost(app)
    }

    func testShareAccountPickerUsesSectionsHierarchySearchAndSelection() {
        let app = launchShare(hierarchy: true)
        openExtension(app)
        app.buttons["shared-transaction-account-0"].tap()
        XCTAssertTrue(app.navigationBars["Choose Account"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Assets"].exists)
        XCTAssertLessThan(app.staticTexts["Checking"].frame.minY, app.staticTexts["Cash"].frame.minY)
        let search = app.searchFields.firstMatch
        search.tap(); search.typeText("Wells")
        let parent = app.staticTexts["Wells Fargo"]
        let child = app.staticTexts["Wells Fargo Cash Wise"]
        XCTAssertTrue(child.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Liabilities"].exists)
        XCTAssertFalse(app.staticTexts["Checking"].exists)
        XCTAssertLessThan(parent.frame.minY, child.frame.minY)
        XCTAssertEqual(child.frame.minX - parent.frame.minX, 22, accuracy: 2)
        child.tap()
        XCTAssertTrue(app.buttons["shared-transaction-account-0"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["shared-transaction-account-0"].label.contains("Wells Fargo Cash Wise"))
        app.buttons["shared-transaction-account-1"].tap()
        let food = app.staticTexts["Food & Dining"]
        let groceries = app.staticTexts["Groceries"]
        XCTAssertTrue(groceries.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Expenses"].exists)
        XCTAssertLessThan(food.frame.minY, groceries.frame.minY)
        XCTAssertEqual(groceries.frame.minX - food.frame.minX, 22, accuracy: 2)
        XCTAssertTrue(app.staticTexts["Pantry essentials and everyday food."].exists)
        XCTAssertTrue(app.staticTexts["USD"].firstMatch.exists)
        XCTAssertTrue(app.images["account-selection-checkmark"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Share account sections and nested expense rows"; shot.lifetime = .keepAlways; add(shot)
        food.tap()
        XCTAssertTrue(app.buttons["shared-transaction-account-1"].label.contains("Food & Dining"))
        app.buttons["receipt-share-cancel"].tap()
        assertReturnedToHost(app)
    }

    func testReceiptAIAutofillsPopupAndPreservesEditedNotes() {
        let app = launchShare(ai: true)
        let baseline = Int(app.staticTexts["share-qa-transaction-count"].label.split(separator: " ").first!)!
        openExtension(app)
        let notes = app.descendants(matching: .any).matching(identifier: "shared-transaction-note").firstMatch
        XCTAssertTrue(notes.waitForExistence(timeout: 10))
        notes.tap(); notes.typeText("Keep my own notes")
        if app.buttons["Done"].exists { app.buttons["Done"].tap() }
        let analyze = app.buttons["share-receipt-ai"]
        for _ in 0..<5 where !analyze.isHittable { app.swipeUp() }
        XCTAssertTrue(analyze.isHittable)
        analyze.tap()
        let replacement = app.buttons["share-receipt-replace-note"]
        XCTAssertTrue(replacement.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.staticTexts["share-receipt-ai-error"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Receipt AI autofill and protected note review"; shot.lifetime = .keepAlways; add(shot)
        for _ in 0..<4 { app.swipeDown() }
        XCTAssertEqual(app.textFields["Payee"].value as? String, "QA Receipt Cafe")
        XCTAssertEqual(app.textFields["Number"].value as? String, "QA-123")
        XCTAssertEqual(app.textFields["shared-transaction-amount-0"].value as? String, "-18.75")
        XCTAssertEqual(notes.value as? String, "Keep my own notes")
        XCTAssertEqual(app.switches["Cleared"].value as? String, "1")
        XCTAssertTrue(app.buttons["receipt-share-save"].isEnabled)
        app.buttons["receipt-share-save"].tap()
        assertReturnedToHost(app)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "\(baseline + 1) transactions"), object: app.staticTexts["share-qa-transaction-count"])
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
    }

    func testPasswordLockedShareKeepsTheReceiptForReviewInTheApp() {
        let app = launchShare(locked: true)
        let baseline = app.staticTexts["share-qa-transaction-count"].label
        openExtension(app)
        XCTAssertTrue(app.navigationBars["Save for Review"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["incoming-journal-picker"].exists, "A locked app must not name journals or accounts here")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Locked share"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["receipt-share-save"].tap()
        XCTAssertTrue(app.navigationBars["New Transaction"].waitForExistence(timeout: 15), "The unlocked app opens the saved receipt for review")
        app.navigationBars["New Transaction"].buttons["Cancel"].tap()
        XCTAssertTrue(app.staticTexts["share-qa-transaction-count"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["share-qa-transaction-count"].label, baseline)
    }

    func testReceiptAIFailureKeepsEditorUsable() {
        let app = launchShare(ai: true, failure: true)
        openExtension(app)
        let analyze = app.buttons["share-receipt-ai"]
        for _ in 0..<5 where !analyze.isHittable { app.swipeUp() }
        XCTAssertTrue(analyze.isHittable); analyze.tap()
        let error = app.staticTexts["share-receipt-ai-error"]
        XCTAssertTrue(error.waitForExistence(timeout: 10))
        XCTAssertTrue(error.label.contains("offline"), error.label)
        XCTAssertTrue(analyze.isEnabled)
        app.buttons["receipt-share-cancel"].tap()
        assertReturnedToHost(app)
    }

    private func assertReturnedToHost(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["receipt-share-save"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Share Unsaved QA Screenshot"].isHittable)
        XCTAssertFalse(app.cells.matching(identifier: "shareCell").firstMatch.exists, "No second share menu should remain")
    }

    private func replaceAmount(_ value: String, in field: XCUIElement) {
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.5)).tap()
        let oldValue = field.value as? String ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: oldValue.count) + value)
    }

    private func launchShare(ai: Bool = false, failure: Bool = false, hierarchy: Bool = false, locked: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "--reset-demo", "--demo-native-share", "--demo-share-sheet"]
            + (ai ? ["--demo-share-ai"] : []) + (failure ? ["--demo-share-ai-failure"] : [])
            + (hierarchy ? ["--demo-hierarchy"] : []) + (locked ? ["--demo-share-locked"] : [])
        app.launch()
        XCTAssertTrue(app.buttons["Share Unsaved QA Screenshot"].waitForExistence(timeout: 10))
        return app
    }
    private func openExtension(_ app: XCUIApplication) {
        app.buttons["Share Unsaved QA Screenshot"].tap()
        let cell = app.cells.matching(NSPredicate(format: "identifier == %@ AND (label == %@ OR label == %@)", "shareCell", "Finances", "Add to Finances")).firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 10), app.debugDescription)
        // Wait for the system's activity cell to finish moving after discovery.
        // Existence alone includes the transient first-launch placeholder.
        var previous = CGRect.zero
        var stableSince = Date()
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let current = cell.frame
            guard cell.isHittable, !current.isEmpty else { return false }
            if current != previous { previous = current; stableSince = Date(); return false }
            return Date().timeIntervalSince(stableSince) >= 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 10), .completed)
        cell.tap()
        XCTAssertTrue(app.buttons["receipt-share-save"].waitForExistence(timeout: 10), "Wait for the extension editor before interacting with its fields")
    }
}
