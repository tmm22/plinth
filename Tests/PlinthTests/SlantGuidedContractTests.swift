import XCTest
@testable import Plinth

/// Compare the routes and parameters Plinth uses with the reviewed contract, without an account or network.
final class SlantGuidedContractTests: XCTestCase {
    func testGuidedSlantRequestsHaveCatalogueRoutes() throws {
        // Pay/cancel and the catalogue switch pass variables. The write environment tests separately check
        // the actual paths and methods. Match literal APIClient calls by method and shape of path.
        let catalogue = Set(EndpointCatalog.load().map {
            $0.id.replacingOccurrences(of: #"\{[^/}]+\}"#, with: "{}", options: .regularExpression)
        })
        var used: Set<String> = ["POST /orders/{}", "DELETE /orders/{}", "GET /components", "GET /stationery"]
        let pattern = try NSRegularExpression(pattern: #"\brequest\("([A-Z]+)", path: "(/[^"]*)""#)
        let sources = ["APIClient", "BatchPay", "DraftConfirmation", "EstimateComparison", "MaterialStock",
                       "ModelsView", "OrderDraftSender", "OrderImport", "OrdersView", "OrderWatch",
                       "Personalisation", "ProductCostCheck", "RecentOrders", "SpendReport", "StudioStore"]
        for file in sources {
            let code = try SourceCheck.file(file + ".swift")
            let calls = pattern.matches(in: code, range: NSRange(code.startIndex..., in: code))
            XCTAssertFalse(calls.isEmpty, "Check the Slant requests in \(file) if the calling convention changed")
            for call in calls {
                let method = (code as NSString).substring(with: call.range(at: 1))
                let path = (code as NSString).substring(with: call.range(at: 2))
                    .replacingOccurrences(of: #"\\\(encodedSegment\([^)]+\)\)"#, with: "{}", options: .regularExpression)
                used.insert(method + " " + path)
            }
        }
        XCTAssertEqual(used.subtracting(catalogue).sorted(), [])
        XCTAssertFalse(used.contains("GET /orders/search"), "Slant treats search as an order ID")
    }

    func testGuidedOrderQueriesMatchTheReviewedParameters() throws {
        let list = try XCTUnwrap(EndpointCatalog.load().first { $0.id == "GET /orders" })
        let platform = "12345678-1234-1234-1234-123456789012"
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let interval = SpendReportInterval(start: date, end: date.addingTimeInterval(86400))
        let filter = OrderFilter(status: "CANCELLED", startDate: interval.start, endDate: interval.end)
        let queries = [
            orderFilterQueryItems(filter, page: 1, limit: listPageSize, platformID: platform),
            orderSearchQueryItems("SLANT_SAMPLE", platformID: platform),
            orderWatchRecentlyUpdatedQuery(platformID: platform),
            orderWatchFetch(id: "SLANT_SAMPLE", platformID: platform).query,
            recentOrdersQuery(page: 2),
            spendReportPeriodQuery(interval, page: 1, platformID: platform)
        ]
        let parameters = list.parameters.filter { $0.location == "query" }
        for query in queries {
            for (name, value) in query {
                let param = try XCTUnwrap(parameters.first { $0.name == name }, "Unknown GET /orders parameter \(name)")
                let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(param.schemaJSON.utf8)) as? [String: Any])
                try validateQueryParameter(name: name, value: value, schema: schema)
            }
            for required in parameters where required.required {
                XCTAssertNotNil(query[required.name], "Missing GET /orders parameter \(required.name)")
            }
        }
    }
}
