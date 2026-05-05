import XCTest
@testable import Litter

@MainActor
final class AppStateDefaultsTests: XCTestCase {
    private let preferredModelKey = "litter.preferredModel"
    private let preferredReasoningEffortKey = "litter.preferredReasoningEffort"

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: preferredModelKey)
        UserDefaults.standard.removeObject(forKey: preferredReasoningEffortKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: preferredModelKey)
        UserDefaults.standard.removeObject(forKey: preferredReasoningEffortKey)
        super.tearDown()
    }

    func testFreshLaunchDefaultsToGPT55XHigh() {
        let state = AppState()

        XCTAssertEqual(state.preferredModel, "gpt-5.5")
        XCTAssertEqual(state.preferredReasoningEffort, "xhigh")
    }
}
