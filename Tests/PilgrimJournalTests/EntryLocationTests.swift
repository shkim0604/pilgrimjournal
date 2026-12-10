#if canImport(XCTest)
import Foundation
@testable import PilgrimJournal
import XCTest

final class EntryLocationTests: XCTestCase {
    func testFormatPlaceNameDeduplicatesAndJoinsHierarchy() {
        XCTAssertEqual(
            EntryLocationService.formatPlaceName(
                name: "역삼동",
                subLocality: "역삼동",
                locality: "강남구",
                administrativeArea: "서울특별시",
                country: "대한민국"
            ),
            "서울특별시 강남구 역삼동"
        )
        XCTAssertEqual(
            EntryLocationService.formatPlaceName(
                name: "Boston",
                subLocality: nil,
                locality: "Boston",
                administrativeArea: "MA",
                country: "United States"
            ),
            "MA Boston"
        )
    }

    func testFormatPlaceNameFallsBackToNameOrCountry() {
        XCTAssertEqual(
            EntryLocationService.formatPlaceName(
                name: "Apple Park",
                subLocality: nil,
                locality: nil,
                administrativeArea: nil,
                country: nil
            ),
            "Apple Park"
        )
        XCTAssertNil(
            EntryLocationService.formatPlaceName(
                name: "  ",
                subLocality: nil,
                locality: nil,
                administrativeArea: nil,
                country: nil
            )
        )
    }
}
#endif
