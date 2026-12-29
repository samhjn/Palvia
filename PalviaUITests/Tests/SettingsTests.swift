import XCTest

final class SettingsTests: BaseTestCase {

    func test_settings_displaysCorrectly() {
        waitForAppReady()
        let tabBar = TabBarPage(app: app)
        let settings = tabBar.switchToSettings()

        settings.verifyIsDisplayed()
        settings.verifyAddProviderButtonExists()
    }

    func test_settings_aboutRowExists() {
        waitForAppReady()
        let tabBar = TabBarPage(app: app)
        let settings = tabBar.switchToSettings()

        settings.verifyAboutRowExists()
    }

    func test_settings_togglesExist() {
        waitForAppReady()
        let tabBar = TabBarPage(app: app)
        let settings = tabBar.switchToSettings()

        settings.verifyTogglesExist()
    }

    func test_settings_tapAbout_navigatesToAboutView() {
        waitForAppReady()
        let tabBar = TabBarPage(app: app)
        let settings = tabBar.switchToSettings()

        settings.tapAbout()

        let backButton = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Should navigate to About view")
    }

    func test_settings_addProviderButton_showsSheet() {
        waitForAppReady()
        let tabBar = TabBarPage(app: app)
        let settings = tabBar.switchToSettings()

        settings.tapAddProvider()

        let sheet = app.navigationBars.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), "Provider edit sheet should appear")
    }

    func test_tokenLimits_acceptTypedValuesAndPresets() {
        waitForAppReady()
        let settings = TabBarPage(app: app).switchToSettings()
        settings.tapAddProvider()
        app.buttons["OpenAI"].tapWhenReady()

        let input = app.buttons[AccessibilityID.Settings.inputTokenBudget]
        let output = app.buttons[AccessibilityID.Settings.outputTokenLimit]
        reveal(output)
        assertCount(32_000, in: input)
        assertCount(4_096, in: output)

        input.tapWhenReady()
        let field = app.textFields[AccessibilityID.Settings.tokenCountField]
        let apply = app.buttons[AccessibilityID.Settings.applyTokenCount]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("96123")
        XCTAssertEqual(field.value as? String, "96123")
        apply.tapWhenReady()
        assertCount(96_123, in: input)

        output.tapWhenReady()
        app.buttons[8_192.formatted()].tapWhenReady()
        assertCount(8_192, in: output)
        output.tapWhenReady()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("255")
        XCTAssertFalse(apply.isEnabled)
        field.typeText("1")
        XCTAssertTrue(apply.isEnabled)
        apply.tapWhenReady()
        app.buttons[AccessibilityID.Settings.saveProvider].tapWhenReady()

        settings.providerRows.firstMatch.tapWhenReady()
        reveal(output)
        assertCount(96_123, in: input)
        assertCount(2_551, in: output)
        input.tapWhenReady()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        app.buttons[AccessibilityID.Settings.resetTokenCount].tapWhenReady()
        assertCount(32_000, in: input)
    }

    func test_modelTokenLimits_overrideAndFollowProviderIndependently() {
        waitForAppReady()
        let settings = TabBarPage(app: app).switchToSettings()
        settings.tapAddProvider()
        app.buttons["OpenAI"].tapWhenReady()

        let model = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "gpt-5.4")).firstMatch
        let input = app.buttons[AccessibilityID.Settings.modelInputTokenBudget]
        let output = app.buttons[AccessibilityID.Settings.modelOutputTokenLimit]
        reveal(model)
        model.tapWhenReady()
        reveal(output)
        assertCount(32_000, in: input)
        assertCount(4_096, in: output)
        input.tapWhenReady()
        app.buttons[128_000.formatted()].tapWhenReady()
        output.tapWhenReady()
        let field = app.textFields[AccessibilityID.Settings.tokenCountField]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("9999")
        app.buttons[AccessibilityID.Settings.applyTokenCount].tapWhenReady()
        app.buttons[AccessibilityID.Settings.saveProvider].tapWhenReady()

        settings.providerRows.firstMatch.tapWhenReady()
        let providerInput = app.buttons[AccessibilityID.Settings.inputTokenBudget]
        let providerOutput = app.buttons[AccessibilityID.Settings.outputTokenLimit]
        reveal(providerOutput)
        assertCount(32_000, in: providerInput)
        assertCount(4_096, in: providerOutput)
        providerInput.tapWhenReady()
        app.buttons[64_000.formatted()].tapWhenReady()
        reveal(model)
        model.tapWhenReady()
        reveal(output)
        assertCount(128_000, in: input)
        assertCount(9_999, in: output)
        input.tapWhenReady()
        app.buttons[AccessibilityID.Settings.resetTokenCount].tapWhenReady()
        assertCount(64_000, in: input)
        assertCount(9_999, in: output)
        output.tapWhenReady()
        app.buttons[AccessibilityID.Settings.resetTokenCount].tapWhenReady()
        assertCount(4_096, in: output)
    }

    func test_agentOverrides_resetIndependentlyAndUpdateChatPreview() {
        waitForAppReady()
        let tabs = TabBarPage(app: app)
        tabs.switchToSettings().tapAddProvider()
        app.buttons["OpenAI"].tapWhenReady()
        app.buttons[AccessibilityID.Settings.saveProvider].tapWhenReady()
        let agents = tabs.switchToAgents()
        agents.createAgent(name: "Test")
        agents.agentRowButtons.firstMatch.tapWhenReady()
        app.navigationBars.buttons.element(boundBy: 1).tapWhenReady()
        // System menus expose the localized action title instead of SwiftUI identifiers.
        app.buttons.matching(NSPredicate(format: "label IN %@", [
            "Model Config", "模型配置", "模型設定", "モデル設定", "모델 설정"
        ])).firstMatch.tapWhenReady()
        let input = app.buttons[AccessibilityID.AgentList.inputBudget]
        let output = app.buttons[AccessibilityID.AgentList.outputLimit]
        let temperature = app.buttons[AccessibilityID.AgentList.temperature]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        assertCount(32_000, in: input)
        assertCount(4_096, in: output)
        input.tapWhenReady()
        app.buttons[64_000.formatted()].tapWhenReady()
        output.tapWhenReady()
        app.textFields[AccessibilityID.Settings.tokenCountField].tapWhenReady()
        app.textFields[AccessibilityID.Settings.tokenCountField].typeText("5300")
        app.buttons[AccessibilityID.Settings.applyTokenCount].tapWhenReady()
        assertCount(64_000, in: input)
        assertCount(5_300, in: output)
        let inherited = temperature.label
        let omitted = ["Not sent", "不发送", "不傳送", "送信なし", "전송하지 않음"]
        temperature.tapWhenReady()
        app.buttons[AccessibilityID.AgentList.omitTemperature].tapWhenReady()
        XCTAssertTrue(omitted.contains { temperature.label.contains($0) })
        temperature.tapWhenReady()
        app.buttons[AccessibilityID.AgentList.followTemperature].tapWhenReady()
        XCTAssertEqual(temperature.label, inherited)
        temperature.tapWhenReady()
        let slider = app.sliders[AccessibilityID.AgentList.temperatureSlider]
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        slider.adjust(toNormalizedSliderPosition: 0.2)
        app.buttons[AccessibilityID.AgentList.applyTemperature].tapWhenReady()
        let before = temperature.label
        XCTAssertNotEqual(before, inherited)
        app.buttons[AccessibilityID.AgentList.thinkingLevel].firstMatch.tapWhenReady()
        app.buttons["High"].firstMatch.tapWhenReady()
        let after = temperature.label
        XCTAssertNotEqual(before, after)
        XCTAssertTrue(omitted.contains { after.contains($0) })
        output.tapWhenReady()
        app.buttons[AccessibilityID.Settings.resetTokenCount].tapWhenReady()
        assertCount(4_096, in: output)
        assertCount(64_000, in: input)

        tabs.switchToSessions().tapNewSession()
        app.buttons[AccessibilityID.NewSessionSheet.agentRow].firstMatch.tapWhenReady()
        app.buttons[AccessibilityID.Chat.menuButton].tapWhenReady()
        app.buttons.matching(NSPredicate(format: "label IN %@", [
            "Effective settings", "生效配置", "生效設定", "適用される設定", "적용되는 설정"
        ])).firstMatch.tapWhenReady()
        XCTAssertTrue(app.staticTexts["gpt-5.4"].firstMatch.waitForExistence(timeout: 5))
        let actual = app.staticTexts[AccessibilityID.Settings.resolvedTemperature].firstMatch
        XCTAssertTrue(omitted.contains { actual.label.contains($0) })
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", 64_000.formatted())).firstMatch.exists)
    }

    func test_temperatureOmission_isSavedForModel() {
        waitForAppReady()
        let settings = TabBarPage(app: app).switchToSettings()
        settings.tapAddProvider()
        app.buttons["OpenAI"].tapWhenReady()

        let model = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "gpt-5.4")).firstMatch
        let mode = app.buttons[AccessibilityID.Settings.temperatureMode]
        reveal(model)
        model.tapWhenReady()
        reveal(mode)
        let initial = mode.label
        mode.tapWhenReady()
        app.buttons[AccessibilityID.Settings.omitTemperature].tapWhenReady()
        let selection = mode.label
        XCTAssertNotEqual(selection, initial)
        app.buttons[AccessibilityID.Settings.saveProvider].tapWhenReady()
        settings.providerRows.firstMatch.tapWhenReady()
        reveal(model)
        model.tapWhenReady()
        reveal(mode)
        XCTAssertEqual(mode.label, selection)
    }

    private func assertCount(_ count: Int, in row: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(row.isHittable || row.waitUntilHittable(), file: file, line: line)
        let value = row.value as? String ?? ""
        XCTAssertEqual(value.filter(\.isNumber), String(count), file: file, line: line)
    }

    private func reveal(_ element: XCUIElement) {
        for _ in 0..<4 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
        XCTAssertTrue(element.waitUntilHittable())
    }
}
