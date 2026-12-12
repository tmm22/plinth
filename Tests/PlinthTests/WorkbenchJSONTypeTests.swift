import XCTest
@testable import Plinth

/// The Workbench checks each typed request against the bundled spec's declared types: containers, strings, booleans,
/// numbers and whole numbers, in bodies and query parameters. Bodies are parsed from JSON text, as the Workbench does,
/// so the numbers and booleans are the ones `JSONSerialization` really produces.
final class WorkbenchJSONTypeTests: XCTestCase {
    private func endpoint(_ id: String) throws -> Endpoint {
        try XCTUnwrap(EndpointCatalog.load().first { $0.id == id }, id)
    }

    private func bodySchema(_ id: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(endpoint(id).bodySchema.utf8)) as? [String: Any])
    }

    private func parameterSchema(_ id: String, _ name: String) throws -> [String: Any] {
        let parameter = try XCTUnwrap(try endpoint(id).parameters.first { $0.name == name }, name)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(parameter.schemaJSON.utf8)) as? [String: Any])
    }

    private func json(_ text: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
    }

    /// The Workbench's own call (`EndpointView.prepare`), with the endpoint's opaque paths.
    private func validate(_ text: String, _ id: String) throws {
        try validateJSON(json(text), schema: bodySchema(id), opaquePaths: workbenchOpaqueBodyPaths(endpointID: id))
    }

    private func assertRefused(_ text: String, _ id: String, saying expected: String, line: UInt = #line) {
        XCTAssertThrowsError(try validate(text, id), line: line) { error in
            XCTAssertTrue(error.localizedDescription.contains(expected), "\(error.localizedDescription) lacks \(expected)", line: line)
        }
    }

    private let file1 = "6f1c2b9e-0000-4000-8000-000000000001"
    private let filament = "6f1c2b9e-0000-4000-8000-000000000002"
    private let platform = "6f1c2b9e-0000-4000-8000-000000000003"

    private func orderBody(item: String = #""type": "PRINT", "quantity": 2"#, extra: String = "") -> String {
        """
        {"platformId": "\(platform)", "customer": {"details": {"email": "a@example.com",
         "address": {"name": "A", "line1": "1 Road", "city": "Town", "state": "CA", "zip": "90001", "country": "US"}}},
         "items": [{\(item), "publicFileServiceId": "\(file1)", "filamentId": "\(filament)"}]\(extra)}
        """
    }

    // MARK: Bodies

    func testAWellFormedDraftStillPassesWithUnknownFieldsAndFreeMetadata() throws {
        XCTAssertNoThrow(try validate(orderBody(), "POST /orders"))
        // Unknown fields, free metadata (additionalProperties) and an unlisted options key pass.
        XCTAssertNoThrow(try validate(orderBody(extra: #", "futureField": [1, {"x": true}], "metadata": {"n": 1, "deep": {"list": [1, "a", null]}}, "options": {"somethingNew": 3}"#), "POST /orders"))
        // A whole number written with a decimal point is still that whole number.
        XCTAssertNoThrow(try validate(orderBody(item: #""type": "PRINT", "quantity": 2.0"#), "POST /orders"))
    }

    func testTheBodyAndItsContainersMustHaveTheirDeclaredTypes() {
        assertRefused("[\(orderBody())]", "POST /orders", saying: "body must be an object.")
        assertRefused(#""hello""#, "POST /orders", saying: "body must be an object.")
        assertRefused(orderBody().replacingOccurrences(of: #""items": ["#, with: #""items": {"first": "#).replacingOccurrences(of: "}]", with: "}}"),
                      "POST /orders", saying: "body.items must be an array.")
        assertRefused(#"{"platformId": "\#(platform)", "customer": [], "items": []}"#, "POST /orders", saying: "body.customer must be an object.")
        assertRefused(#"{"platformId": "\#(platform)", "customer": {"details": "a@example.com"}, "items": []}"#, "POST /orders",
                      saying: "body.customer.details must be an object.")
        assertRefused(orderBody(item: #""type": "PRINT", "quantity": 1, "options": "fast""#), "POST /orders", saying: "body.items[0].options must be an object.")
        assertRefused(orderBody(extra: #", "metadata": ["a"]"#), "POST /orders", saying: "body.metadata must be an object.")
        assertRefused(#"{"publicIds": "\#(file1)"}"#, "POST /files/batch", saying: "body.publicIds must be an array.")
        assertRefused(#"{"publicIds": [42]}"#, "POST /files/batch", saying: "body.publicIds[0] must be a string.")
        assertRefused(#"{"publicIds": {"0": "SLANT_1"}}"#, "POST /orders/batch", saying: "body.publicIds must be an array.")
    }

    func testQuantitiesMustBeWholeNumbersNotTextBooleansOrFractions() {
        for bad in [#""2""#, "true", "false", "1.5", "0.999", "1e300", "9007199254740993.5", "[2]", #"{"n": 2}"#] {
            assertRefused(orderBody(item: #""type": "PRINT", "quantity": \#(bad)"#), "POST /orders", saying: "body.items[0].quantity must be a whole number.")
            assertRefused(#"{"options": {"filamentId": "\#(filament)", "quantity": \#(bad)}}"#, "POST /files/{publicFileId}/estimate",
                          saying: "body.options.quantity must be a whole number.")
        }
        // The bound still applies once the type is right.
        assertRefused(orderBody(item: #""type": "PRINT", "quantity": 0"#), "POST /orders", saying: "must be at least")
        XCTAssertNoThrow(try validate(#"{"options": {"filamentId": "\#(filament)", "quantity": 3}}"#, "POST /files/{publicFileId}/estimate"))
    }

    func testOptionalIsNotNullableAndNullArrayMembersCannotSkipTheItemSchema() {
        assertRefused(#"{"publicIds": [null]}"#, "POST /orders/batch", saying: "body.publicIds[0] can’t be null.")
        assertRefused(#"{"options": {"quantity": null}}"#, "POST /files/{publicFileId}/estimate", saying: "body.options.quantity can’t be null.")
        XCTAssertNoThrow(try validateJSON(NSNull(), schema: ["type": "string", "nullable": true]))
    }

    func testStringFieldsRefuseNumbersBooleansAndContainers() {
        assertRefused(#"{"options": {"filamentId": 7}}"#, "POST /files/{publicFileId}/estimate", saying: "body.options.filamentId must be a string.")
        assertRefused(orderBody(item: #""type": true, "quantity": 1"#), "POST /orders", saying: "body.items[0].type must be a string.")
        assertRefused(#"{"name": ["shop"], "url": "https://shop.example.com"}"#, "POST /platforms", saying: "body.name must be a string.")
        assertRefused(#"{"scadCode": 1}"#, "POST /files/openScad", saying: "body.scadCode must be a string.")
        assertRefused(#"{"ownerId": 12}"#, "PATCH /files/{publicFileId}", saying: "body.ownerId must be a string.")
    }

    func testExistingRequiredAndBlankRulesAreUnchanged() {
        // A required field that is null or blank is still "required", not a type error.
        assertRefused(#"{"platformId": null, "customer": {}, "items": []}"#, "POST /orders", saying: "body.platformId is required.")
        assertRefused(#"{"name": "  ", "url": "https://shop.example.com"}"#, "POST /platforms", saying: "body.name is required.")
        // An optional blank string still passes; an empty ID is still refused with its own message.
        XCTAssertNoThrow(try validate(#"{"name": "Shop", "url": "https://shop.example.com", "description": ""}"#, "POST /platforms"))
        assertRefused(#"{"options": {"filamentId": ""}}"#, "POST /files/{publicFileId}/estimate", saying: "filamentId is empty")
    }

    func testEveryBodyTemplateHasItsDeclaredTypes() throws {
        let typeWords = ["must be an object", "must be an array", "must be a string", "must be true or false",
                         "must be a whole number", "must be a number", "must be a finite number"]
        for endpoint in EndpointCatalog.load() where !endpoint.bodyTemplate.isEmpty {
            do {
                try validate(endpoint.bodyTemplate, endpoint.id)
            } catch {
                // Templates may leave required text blank for the user to fill in, never a wrong type.
                XCTAssertFalse(typeWords.contains { error.localizedDescription.contains($0) }, "\(endpoint.id): \(error.localizedDescription)")
            }
        }
    }

    // MARK: confirm-upload's opaque placeholder

    /// Slant's `direct-upload` placeholder as it may really come back: an internal numeric `id`, nulls in optional
    /// fields, and fields shaped unlike the spec's `File`.
    private let placeholder = #"""
    {"filePlaceholder": {"id": 9999, "publicFileServiceId": "6f1c2b9e-0000-4000-8000-000000000001", "name": "Benchy",
     "platformId": "6f1c2b9e-0000-4000-8000-000000000003", "type": "stl", "notes": null,
     "createdAt": 1767225600000, "updatedAt": null, "fileURL": null, "metrics": {"x": "12.5", "y": null, "supportRequired": "no",
     "units": "mm", "volume": [1, 2]}, "STLMetrics": null, "somethingNew": {"nested": [true, null]}}}
    """#

    func testConfirmUploadSendsSlantsPlaceholderWhateverItsFieldsLookLike() throws {
        XCTAssertNoThrow(try validate(placeholder, "POST /files/confirm-upload"))
        XCTAssertNoThrow(try validate(#"{"filePlaceholder":{"type":"STL"}}"#, "POST /files/confirm-upload"))
        // Without the exemption the spec's `File` types would refuse it, so the exemption is what lets it through.
        XCTAssertThrowsError(try validateJSON(json(placeholder), schema: bodySchema("POST /files/confirm-upload")))
        XCTAssertNoThrow(try validate(#"{"filePlaceholder": {}}"#, "POST /files/confirm-upload"))
    }

    func testConfirmUploadStillNeedsThePlaceholderAsAnObject() {
        assertRefused(#"{"filePlaceholder": "6f1c2b9e-0000-4000-8000-000000000001"}"#, "POST /files/confirm-upload",
                      saying: "body.filePlaceholder must be an object.")
        assertRefused(#"{"filePlaceholder": [{}]}"#, "POST /files/confirm-upload", saying: "body.filePlaceholder must be an object.")
        assertRefused(#"{"filePlaceholder": null}"#, "POST /files/confirm-upload", saying: "body.filePlaceholder is required.")
        assertRefused(#"[]"#, "POST /files/confirm-upload", saying: "body must be an object.")
    }

    func testOnlyConfirmUploadHasAnOpaqueField() throws {
        XCTAssertEqual(workbenchOpaqueBodyPaths(endpointID: "POST /files/confirm-upload"), ["body.filePlaceholder"])
        for endpoint in EndpointCatalog.load() where endpoint.id != "POST /files/confirm-upload" {
            XCTAssertTrue(workbenchOpaqueBodyPaths(endpointID: endpoint.id).isEmpty, endpoint.id)
        }
        // The spec's boolean is still checked where it isn't opaque.
        let schema = try bodySchema("POST /files/confirm-upload")
        let placeholderSchema = try XCTUnwrap((schema["properties"] as? [String: Any])?["filePlaceholder"] as? [String: Any])
        let metricsSchema = try XCTUnwrap((placeholderSchema["properties"] as? [String: Any])?["metrics"] as? [String: Any])
        XCTAssertNoThrow(try validateJSON(json(#"{"supportRequired": true, "x": 1.5}"#), schema: metricsSchema))
        XCTAssertThrowsError(try validateJSON(json(#"{"supportRequired": 1}"#), schema: metricsSchema)) { error in
            XCTAssertTrue(error.localizedDescription.contains("must be true or false"), error.localizedDescription)
        }
        XCTAssertThrowsError(try validateJSON(json(#"{"x": false}"#), schema: metricsSchema)) { error in
            XCTAssertTrue(error.localizedDescription.contains("body.x must be a number."), error.localizedDescription)
        }
    }

    // MARK: Query parameters

    func testIntegerQueryParametersMustBeFiniteWholeNumbers() throws {
        for (id, name) in [("GET /orders", "page"), ("GET /orders", "limit"), ("GET /files", "page"), ("GET /files", "limit")] {
            let schema = try parameterSchema(id, name)
            XCTAssertEqual(schema["type"] as? String, "integer", "\(id) \(name)")
            for good in ["1", "2", "200"] {
                XCTAssertNoThrow(try validateQueryParameter(name: name, value: good, schema: schema), "\(id) \(name)=\(good)")
            }
            for bad in ["1.5", "2.0", "1e2", "0x10", "nan", "NaN", "inf", "-inf", "infinity", "99999999999999999999", "two"] {
                XCTAssertThrowsError(try validateQueryParameter(name: name, value: bad, schema: schema), "\(id) \(name)=\(bad)")
            }
            XCTAssertThrowsError(try validateQueryParameter(name: name, value: "0", schema: schema), "the minimum still applies")
        }
        XCTAssertThrowsError(try validateQueryParameter(name: "limit", value: "201", schema: parameterSchema("GET /orders", "limit")))
        XCTAssertThrowsError(try validateQueryParameter(name: "page", value: "1.5", schema: parameterSchema("GET /orders", "page"))) { error in
            XCTAssertEqual(error.localizedDescription, "page must be a whole number.")
        }
        XCTAssertThrowsError(try validateQueryParameter(name: "page", value: "inf", schema: parameterSchema("GET /orders", "page"))) { error in
            XCTAssertEqual(error.localizedDescription, "page must be a finite number.")
        }
    }

    func testNumberQueryParametersRefuseNonFiniteValuesOnly() throws {
        let schema: [String: Any] = ["type": "number", "minimum": 0]
        XCTAssertNoThrow(try validateQueryParameter(name: "weight", value: "1.5", schema: schema))
        for bad in ["nan", "inf", "+infinity"] {
            XCTAssertThrowsError(try validateQueryParameter(name: "weight", value: bad, schema: schema), bad)
        }
        // Text parameters are untouched.
        XCTAssertNoThrow(try validateQueryParameter(name: "publicId", value: "1.5", schema: parameterSchema("GET /orders", "publicId")))
    }
}
