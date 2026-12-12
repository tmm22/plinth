import XCTest
@testable import Plinth

/// Tracking for Your Shop leaves out cancelled orders: read-only GETs on 12 Dec 2026 showed CANCELLED Slant orders still
/// carrying `fulfillment.status` SHIPPED and tracking. The orders stay in the general Orders data (detail, export).
/// Fictional IDs and tracking numbers only.
final class ShopFollowUpCancelledTests: XCTestCase {
    private func order(publicId: String? = nil, id: String? = nil, status: String, tracking: [String]? = nil,
                       fulfillmentStatus: String? = nil, shopify: String? = nil,
                       created: String = "2026-12-01T10:00:00Z") -> [String: Any] {
        var values: [String: Any] = ["status": status, "createdAt": created]
        if let publicId { values["publicId"] = publicId }
        if let id { values["id"] = id }
        var fulfillment: [String: Any] = [:]
        if let tracking { fulfillment["trackingNumbers"] = tracking }
        if let fulfillmentStatus { fulfillment["status"] = fulfillmentStatus }
        if !fulfillment.isEmpty { values["fulfillment"] = fulfillment }
        if let shopify { values["metadata"] = ["source": "shopify", "sourceOrderId": shopify] }
        return values
    }

    private func record(_ values: [String: Any]) -> Record { Record(values: values) }

    private func listedIDs(_ records: [Record], done: Set<String> = [], showDone: Bool = false) -> [String] {
        let groups = shopFollowUpGroups(records, done: done, showDone: showDone)
        return (groups.imported + groups.notImported).map(\.id)
    }

    private func listed(_ records: [Record]) -> [ShopFollowUpEntry] {
        let groups = shopFollowUpGroups(records, done: [])
        return groups.imported + groups.notImported
    }

    // MARK: The cancelled copy itself

    func testCancelledOrdersWithShippedRecordAndTrackingAreLeftOutOfEveryAction() {
        let records = [
            record(order(publicId: "SLANT_C1", status: "CANCELLED", tracking: ["1Z999AA10123456784"],
                         fulfillmentStatus: "SHIPPED", shopify: "#2001")),
            record(order(publicId: "SLANT_S1", status: "SHIPPED", tracking: ["9400100000000000000001"],
                         fulfillmentStatus: "SHIPPED", shopify: "#2002"))
        ]
        let entries = listed(records)
        XCTAssertEqual(entries.map(\.id), ["SLANT_S1"])
        XCTAssertEqual(shopifyTrackingCSVRows(entries).map(\.first), ["#2002"])
        XCTAssertEqual(shopifyTrackingCandidates(entries, done: []).map(\.id), ["SLANT_S1"])
    }

    func testEverySpellingCaseAndPaddingOfCancelledIsLeftOut() {
        for status in ["CANCELLED", "CANCELED", "cancelled", "Canceled", " CANCELLED ", "\tcanceled\n"] {
            let records = [record(order(publicId: "SLANT_C", status: status, tracking: ["LONE1"], fulfillmentStatus: "SHIPPED"))]
            XCTAssertTrue(listedIDs(records).isEmpty, status)
        }
        // Words that merely contain it, or other statuses, aren't cancelled.
        for status in ["SHIPPED", "PRINTING", "SUBMITTED", "CANCELLATION_REQUESTED", ""] {
            let records = [record(order(publicId: "SLANT_K", status: status, tracking: ["LONE1"]))]
            XCTAssertEqual(listedIDs(records), ["SLANT_K"], status)
        }
    }

    func testAnOrderEnvelopeIsReadForTheStatusAndIDs() {
        let wrapped = record(["order": order(publicId: "SLANT_W", status: "canceled", tracking: ["LONE1"])])
        XCTAssertTrue(listedIDs([wrapped]).isEmpty)
        let stale = record(order(publicId: "SLANT_W", status: "SHIPPED", tracking: ["LONE1"]))
        XCTAssertTrue(listedIDs([stale, wrapped]).isEmpty, "the envelope's ID ties it to the stale copy")
    }

    // MARK: The loaded list and the recent read disagree

    func testAStaleShippedCopyIsLeftOutWhenTheOtherCopyIsCancelledWithoutTracking() {
        let staleLoaded = record(order(publicId: "SLANT_1", status: "SHIPPED", tracking: ["1Z999AA10123456784"],
                                       fulfillmentStatus: "SHIPPED", shopify: "#3001"))
        let cancelledRecent = record(order(publicId: "SLANT_1", status: "CANCELLED"))
        XCTAssertTrue(listedIDs([staleLoaded, cancelledRecent]).isEmpty, "loaded first, then the read")
        XCTAssertTrue(listedIDs([cancelledRecent, staleLoaded]).isEmpty, "either order")
        XCTAssertTrue(shopifyTrackingCandidates(listed([staleLoaded, cancelledRecent]), done: []).isEmpty)
        XCTAssertTrue(shopifyTrackingCSVRows(listed([staleLoaded, cancelledRecent])).isEmpty)
    }

    func testAStalePrintingCopyWithAShippedRecordIsLeftOutToo() {
        // The display status lag (production status, shipping record SHIPPED) shows SHIPPED, but the read says cancelled.
        let staleLoaded = record(order(publicId: "SLANT_2", status: "PRINTING", tracking: ["LONE2"], fulfillmentStatus: "SHIPPED"))
        let cancelledRecent = record(order(publicId: "SLANT_2", status: "CANCELLED", tracking: ["LONE2"], fulfillmentStatus: "SHIPPED"))
        XCTAssertTrue(listedIDs([staleLoaded, cancelledRecent]).isEmpty)
    }

    func testCopiesNamingTheOrderByDifferentIDsAreTiedTogether() {
        // The loaded copy names the order only by `id`; the read's cancelled copy carries both IDs.
        let staleByID = record(order(id: "4f1c2d3e-0000-4000-8000-000000000001", status: "SHIPPED", tracking: ["LONE3"],
                                     shopify: "#3003"))
        let cancelledBoth = record(order(publicId: "SLANT_3", id: "4f1c2d3e-0000-4000-8000-000000000001", status: "CANCELLED"))
        XCTAssertTrue(listedIDs([staleByID, cancelledBoth]).isEmpty)

        // Tied through a third copy: the cancelled copy names only `id`, the listed one only `publicId`.
        let both = record(order(publicId: "SLANT_4", id: "uuid-4", status: "SHIPPED"))
        let cancelledByID = record(order(id: "uuid-4", status: "CANCELLED"))
        let staleByPublicID = record(order(publicId: "SLANT_4", status: "SHIPPED", tracking: ["LONE4"]))
        XCTAssertTrue(listedIDs([staleByPublicID, both, cancelledByID]).isEmpty)

        // Padding around an ID doesn't break the tie.
        let padded = record(order(publicId: " SLANT_5 ", status: "CANCELLED"))
        let stale = record(order(publicId: "SLANT_5", status: "SHIPPED", tracking: ["LONE5"]))
        XCTAssertTrue(listedIDs([stale, padded]).isEmpty)
    }

    func testExplainsHiddenTrackingAndKeepsCancellationsAcrossPartialReads() throws {
        let stale = record(order(publicId: "SLANT_A", status: "SHIPPED", tracking: ["one"]))
        let cancelled = record(order(publicId: "slant_a", status: "CANCELLED", tracking: ["one"]))
        let other = record(order(publicId: "SLANT_B", status: "CANCELLED", tracking: ["two"]))
        let draft = record(order(publicId: "SLANT_C", status: "CANCELLED"))
        let records = [stale, cancelled, other, draft]
        let groups = shopFollowUpGroups(records, done: [])
        XCTAssertTrue(groups.notImported.isEmpty)
        XCTAssertEqual(groups.cancelledCount, 2)
        XCTAssertTrue(try XCTUnwrap(groups.cancellationNotice).contains("2 cancelled orders"))
        let empty = shopFollowUpEmptyText(doneCount: 0, listLimit: nil, reading: false, recent: nil, cancelledCount: 2)
        XCTAssertTrue(empty.contains("Only cancelled orders"))
        let later = shopFollowUpGroups([stale], done: [], knownCancelled: shopFollowUpCancelledOrderIDs(records))
        XCTAssertTrue(later.notImported.isEmpty)
        XCTAssertTrue(try XCTUnwrap(later.cancellationNotice).contains("1 cancelled order with tracking"))
        XCTAssertNil(shopFollowUpGroups([stale, draft], done: []).cancellationNotice)
    }

    func testANumericIDTiesCopiesToo() {
        let cancelled = record(["id": 9_001, "status": "CANCELLED"])
        let stale = record(["id": "9001", "status": "SHIPPED", "fulfillment": ["trackingNumbers": ["LONE6"]]])
        XCTAssertTrue(listedIDs([stale, cancelled]).isEmpty)
    }

    func testOrdersSharingOnlyANameAreNotTiedTogether() {
        let cancelled = record(["name": "Shared name", "status": "CANCELLED"])
        let other = record(["publicId": "SLANT_7", "name": "Shared name", "status": "SHIPPED",
                            "fulfillment": ["trackingNumbers": ["LONE7"]]])
        XCTAssertEqual(listedIDs([other, cancelled]), ["SLANT_7"])
    }

    // MARK: What stays as before

    func testOtherOrdersKeepTheLoadedAndRecentFallback() {
        // The loaded copy has no tracking yet; the read's copy has it. An unrelated cancelled order changes nothing.
        let loaded = record(order(publicId: "SLANT_8", status: "PRINTING"))
        let recent = record(order(publicId: "SLANT_8", status: "SHIPPED", tracking: ["LONE8"], shopify: "#3008"))
        let unrelated = record(order(publicId: "SLANT_9", status: "CANCELLED", tracking: ["LONE9"]))
        let entries = listed([loaded, unrelated, recent])
        XCTAssertEqual(entries.map(\.id), ["SLANT_8"])
        XCTAssertEqual(entries.first?.trackingNumbers, ["LONE8"])
        XCTAssertEqual(shopifyTrackingCandidates(entries, done: []).map(\.id), ["SLANT_8"])
    }

    func testAnOrderNamedByDifferentIDsInTwoCopiesIsListedOnce() {
        let loaded = record(order(publicId: "SLANT_10", id: "uuid-10", status: "SHIPPED", tracking: ["LONE10"]))
        let recent = record(order(id: "uuid-10", status: "SHIPPED", tracking: ["LONE10"]))
        XCTAssertEqual(listedIDs([loaded, recent]), ["SLANT_10"])
    }

    func testCancelledDoneOrdersAreNeitherCountedNorShown() {
        let records = [
            record(order(publicId: "SLANT_11", status: "CANCELLED", tracking: ["LONE11"])),
            record(order(publicId: "SLANT_12", status: "SHIPPED", tracking: ["LONE12"]))
        ]
        let groups = shopFollowUpGroups(records, done: ["SLANT_11", "SLANT_12"], showDone: true)
        XCTAssertEqual(groups.doneCount, 1)
        XCTAssertEqual((groups.imported + groups.notImported).map(\.id), ["SLANT_12"])
    }

    func testTheCSVLeavesOutACancelledEntryHandedToItDirectly() throws {
        let entry = try XCTUnwrap(shopFollowUpEntry(record(order(publicId: "SLANT_13", status: " Canceled ",
                                                                  tracking: ["LONE13"], shopify: "#3013"))))
        XCTAssertTrue(shopifyTrackingCSVRows([entry]).isEmpty)
        XCTAssertTrue(shopifyTrackingCandidates([entry], done: []).isEmpty)
    }

    func testCancelledOrdersStayInTheGeneralOrderData() throws {
        // The entry builder, the display status and Export Orders are unchanged: only the shop actions leave them out.
        let values = order(publicId: "SLANT_14", status: "CANCELLED", tracking: ["LONE14"], fulfillmentStatus: "SHIPPED")
        XCTAssertEqual(orderDisplayStatus(values), "CANCELLED")
        XCTAssertEqual(orderTrackingNumbers(values), ["LONE14"])
        XCTAssertNotNil(shopFollowUpEntry(record(values)))
        let csv = ordersCSV([record(values)], includeAddresses: false)
        XCTAssertTrue(csv.contains("SLANT_14"))
        XCTAssertTrue(csv.contains("LONE14"))
    }
}
