import XCTest
@testable import LodyCore

final class SessionTitleRegenerationTests: XCTestCase {
  func testAvailabilityReflectsArchivedOfflineUnsupportedAndUnknownPresence() {
    XCTAssertEqual(
      SessionTitleRegenerationPolicy.availability(
        archived: true,
        machineId: "m1",
        presenceStatus: "online",
        capabilities: ["sessionTitleRegeneration": 1]
      ),
      .archived
    )
    XCTAssertEqual(
      SessionTitleRegenerationPolicy.availability(
        archived: false,
        machineId: "m1",
        presenceStatus: "offline",
        capabilities: ["sessionTitleRegeneration": 1]
      ),
      .offline
    )
    XCTAssertEqual(
      SessionTitleRegenerationPolicy.availability(
        archived: false,
        machineId: "m1",
        presenceStatus: "unknown",
        capabilities: ["sessionTitleRegeneration": 1]
      ),
      .available
    )
    XCTAssertEqual(
      SessionTitleRegenerationPolicy.availability(
        archived: false,
        machineId: "m1",
        presenceStatus: "online",
        capabilities: ["messageQuotes": 1]
      ),
      .unsupported
    )
    XCTAssertEqual(
      SessionTitleRegenerationPolicy.availability(
        archived: false,
        machineId: "m1",
        presenceStatus: "online",
        capabilities: nil
      ),
      .unsupported
    )
  }
}
