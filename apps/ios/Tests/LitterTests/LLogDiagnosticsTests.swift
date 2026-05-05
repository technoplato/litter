import XCTest
@testable import Litter

final class LLogDiagnosticsTests: XCTestCase {
    func testDiagnosticsRedactionRemovesCommonSecrets() {
        let raw = """
        OPENAI_API_KEY=sk-test-value
        Authorization: Bearer bearer-test-value
        {"password":"secret","apiKey":"sk-json-value","message":"keep me"}
        """

        let redacted = LLog.redactForDiagnostics(raw)

        XCTAssertFalse(redacted.contains("sk-test-value"))
        XCTAssertFalse(redacted.contains("bearer-test-value"))
        XCTAssertFalse(redacted.contains("secret"))
        XCTAssertFalse(redacted.contains("sk-json-value"))
        XCTAssertTrue(redacted.contains("keep me"))
    }
}
