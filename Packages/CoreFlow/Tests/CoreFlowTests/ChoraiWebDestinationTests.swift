import XCTest
@testable import CoreFlow

final class ChoraiWebDestinationTests: XCTestCase {
    func testPolicyLinksUseTheWebsiteAndNoCredentialsOrQuery() {
        XCTAssertEqual(ChoraiWebDestination.privacy.absoluteString, "https://chorai.app/privacy")
        XCTAssertEqual(ChoraiWebDestination.terms.absoluteString, "https://chorai.app/terms")
    }

    func testReportUsesReachableCanonicalHost() {
        XCTAssertEqual(
            ChoraiWebDestination.report.absoluteString,
            "https://chorai.app/report"
        )
        XCTAssertEqual(ChoraiWebDestination.report.host, "chorai.app")
    }
}
