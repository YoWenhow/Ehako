import XCTest

final class EhakoUITests: XCTestCase {
    @MainActor
    func testColdLaunchAndTabNavigation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let settings = app.tabBars.buttons["设置"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        let downloads = app.tabBars.buttons["下载"]
        downloads.tap()
        XCTAssertTrue(downloads.isSelected)
        app.tabBars.buttons["资料库"].tap()
        XCTAssertTrue(app.tabBars.buttons["资料库"].isSelected)
    }

    @MainActor
    func testGuestLoginRowOpensAwayFromTextAndRejectsEmptyImport() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let settings = app.tabBars.buttons["设置"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        let account = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "当前账号")).firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: 5))
        try XCTSkipUnless(account.label.hasSuffix("未登录"), "仅在未登录的模拟器上检查本机导入")
        account.tap()

        let login = app.descendants(matching: .any).matching(identifier: "登录").firstMatch
        XCTAssertTrue(login.waitForExistence(timeout: 5))
        login.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.2)).tap()
        let local = app.buttons["本机 Cookie 导入"]
        XCTAssertTrue(local.waitForExistence(timeout: 5))
        local.tap()
        let save = app.buttons["验证并保存"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        let invalid = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "字段格式不正确")).firstMatch
        XCTAssertTrue(invalid.waitForExistence(timeout: 5))
        app.buttons["取消"].tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 5))
        XCTAssertTrue(login.isHittable)
    }
}
