import XCTest
@testable import OllamaBar

final class UpdateCheckerTests: XCTestCase {

    func test_comparesVersionsNumerically() {
        XCTAssertTrue(UpdateChecker.isNewer("4.0.10", than: "4.0.9"), "10 > 9, not a string compare")
        XCTAssertTrue(UpdateChecker.isNewer("v4.0.0", than: "3.1.0"))
        XCTAssertTrue(UpdateChecker.isNewer("4.1", than: "4.0.5"))
        XCTAssertFalse(UpdateChecker.isNewer("4.1", than: "4.1.0"), "missing parts count as zero")
        XCTAssertFalse(UpdateChecker.isNewer("3.1.0", than: "4.0.0"))
        XCTAssertFalse(UpdateChecker.isNewer("4.0.0", than: "4.0.0"))
    }

    func test_devBuildsNeverAskToUpdate() {
        XCTAssertFalse(UpdateChecker.isNewer("9.9.9", than: "dev"))
        XCTAssertFalse(UpdateChecker.isNewer("nightly", than: "4.0.0"))
    }

    func test_preReleaseSuffixIsIgnoredForTheNumber() {
        XCTAssertEqual(UpdateChecker.components("v4.0.1-beta.2"), [4, 0, 1])
    }

    private func release(tag: String, draft: Bool = false, prerelease: Bool = false) -> Data {
        Data(#"{"tag_name":"\#(tag)","html_url":"https://github.com/hansraj316/OllamaBar/releases/tag/\#(tag)","draft":\#(draft),"prerelease":\#(prerelease),"assets":[]}"#.utf8)
    }

    func test_offersANewerStableRelease() {
        let update = UpdateChecker.update(from: release(tag: "v4.0.1"), currentVersion: "4.0.0")
        XCTAssertEqual(update?.version, "4.0.1")
        XCTAssertEqual(update?.htmlURL.absoluteString, "https://github.com/hansraj316/OllamaBar/releases/tag/v4.0.1")
    }

    func test_skipsSameVersionDraftsAndPrereleases() {
        XCTAssertNil(UpdateChecker.update(from: release(tag: "v4.0.0"), currentVersion: "4.0.0"))
        XCTAssertNil(UpdateChecker.update(from: release(tag: "v5.0.0", draft: true), currentVersion: "4.0.0"))
        XCTAssertNil(UpdateChecker.update(from: release(tag: "v5.0.0", prerelease: true), currentVersion: "4.0.0"))
        XCTAssertNil(UpdateChecker.update(from: Data("{}".utf8), currentVersion: "4.0.0"), "garbage is ignored")
    }

    func test_settingDefaultsOnAndSurvivesOldFiles() throws {
        XCTAssertTrue(Settings().checkForUpdates)
        let legacy = try JSONDecoder().decode(Settings.self, from: Data(#"{"proxyPort":11435}"#.utf8))
        XCTAssertTrue(legacy.checkForUpdates)
    }
}
