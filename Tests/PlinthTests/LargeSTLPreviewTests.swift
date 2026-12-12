import XCTest
@testable import Plinth

/// The inspector's display-only preview of STLs above the tools' 500,000-triangle limit (ModelPreview.swift).
final class LargeSTLPreviewTests: XCTestCase {
    /// A binary STL with `count` copies of one triangle spanning 10 × 20 × 5 mm. `declared` lets a
    /// test write a header count that disagrees with the data.
    private func binarySTL(count: Int, declared: Int? = nil) -> Data {
        var data = Data(count: 84 + count * 50)
        let triangle: [Float] = [0, 0, 1, 0, 0, 0, 10, 0, 0, 0, 20, 5]
        var record = Data()
        for value in triangle { withUnsafeBytes(of: value.bitPattern.littleEndian) { record.append(contentsOf: $0) } }
        record.append(contentsOf: [0, 0])
        data.withUnsafeMutableBytes { raw in
            let header = Array("binary model".utf8)
            for (i, byte) in header.enumerated() { raw[i] = byte }
            let words = UInt32(declared ?? count).littleEndian
            withUnsafeBytes(of: words) { for i in 0..<4 { raw[80 + i] = $0[i] } }
            record.withUnsafeBytes { source in
                var offset = 84
                while offset + 50 <= raw.count, (offset - 84) / 50 < count {
                    raw.baseAddress!.advanced(by: offset).copyMemory(from: source.baseAddress!, byteCount: 50)
                    offset += 50
                }
            }
        }
        return data
    }

    private func mesh(triangles: Int) -> STLMesh {
        STLMesh(vertices: [Float](repeating: 0, count: triangles * 9), minimum: .zero, maximum: SIMD3<Float>(10, 20, 5))
    }

    private func preview(triangles: Int) -> PreviewModel {
        PreviewModel(mesh: mesh(triangles: triangles), format: .stl, objectCount: 1, partExtents: [SIMD3<Float>(10, 20, 5)])
    }

    func testLimitsAreUnchangedAndTheDisplayLimitIsAMillion() {
        XCTAssertEqual(STLMesh.maximumTriangles, 500_000)
        XCTAssertEqual(STLMesh.maximumBytes, 128 * 1024 * 1024)
        XCTAssertEqual(previewDisplayMaximumTriangles, 1_000_000)
        XCTAssertLessThanOrEqual(84 + previewDisplayMaximumTriangles * 50, STLMesh.maximumBytes)
    }

    func testInspectorAndAutomaticPreparationRespectTheToolsLimit() throws {
        let inspector = try SourceCheck.file("ModelPreview.swift")
        assertSourceContains(inspector, "onModelChange?(url, previewModelForTools(loaded), previewIsDisplayOnly(loaded))",
                             "the Models inspector never hands a display-only mesh to the editing or saving tools")
        let source = try SourceCheck.file("PrintPreparation.swift")
        let automatic = try SourceCheck.body(of: "func considerPrintPreparation(for model: LocalModel, origin: ModelImportOrigin)", in: source)
        assertSourceOrder(automatic, "if stlExceedsPrintToolLimit(at: model.url)", before: "printPreparationQueue.enqueue(",
                          "a known oversized STL is skipped before the automatic job is queued")
        assertSourceContains(automatic, "recordPrintPreparationStatus(PrintPreparationStatus(outcome: .noCopy,",
                             "the skipped job is recorded on the original")
    }

    func testToolsReceiveModelsUpToTheirLimitOnly() {
        XCTAssertNil(previewModelForTools(nil))
        XCTAssertNotNil(previewModelForTools(preview(triangles: 1)))
        XCTAssertNotNil(previewModelForTools(preview(triangles: 500_000)))
        XCTAssertFalse(previewIsDisplayOnly(preview(triangles: 500_000)))
        XCTAssertNil(previewDisplayOnlyNotice(preview(triangles: 500_000)))
        XCTAssertNil(previewModelForTools(preview(triangles: 500_001)))
        XCTAssertTrue(previewIsDisplayOnly(preview(triangles: 500_001)))
        XCTAssertNil(previewModelForTools(preview(triangles: 1_000_000)))
    }

    func testDisplayOnlyNoticeSaysWhatTheLimitMeans() throws {
        let notice = try XCTUnwrap(previewDisplayOnlyNotice(preview(triangles: 600_000)))
        XCTAssertTrue(notice.contains("View only"))
        XCTAssertTrue(notice.contains("upload the original file"))
        XCTAssertTrue(notice.contains(STLMesh.maximumTriangles.formatted()))
    }

    func testJustOverTheToolsLimitIsShownWithAccurateFigures() throws {
        let data = binarySTL(count: 500_001)
        XCTAssertThrowsError(try STLMesh.parse(data)) { XCTAssertEqual($0 as? STLMesh.ParseError, .oversized) }
        XCTAssertThrowsError(try parsePreviewModel(data, format: .stl)) { XCTAssertEqual($0 as? STLMesh.ParseError, .oversized) }
        let model = try parsePreviewModel(data, format: .stl, forInspector: true)
        XCTAssertEqual(model.mesh.triangleCount, 500_001)
        XCTAssertEqual(previewDimensionsLabel(model), "10.0 × 20.0 × 5.0 mm")
        XCTAssertTrue(previewIsDisplayOnly(model))
        XCTAssertNil(previewModelForTools(model))
    }

    func testTheDisplayLimitIsInclusiveAndOneMoreIsRefused() throws {
        let atLimit = try parsePreviewModel(binarySTL(count: 1_000_000), format: .stl, forInspector: true)
        XCTAssertEqual(atLimit.mesh.triangleCount, 1_000_000)
        XCTAssertThrowsError(try parsePreviewModel(binarySTL(count: 1_000_001), format: .stl, forInspector: true)) {
            XCTAssertEqual($0 as? STLMesh.ParseError, .oversized)
            let message = previewFailureMessage($0, url: URL(fileURLWithPath: "model.stl"))
            XCTAssertTrue(message.contains(previewDisplayMaximumTriangles.formatted()))
            XCTAssertFalse(message.contains("500,000"))
        }
    }

    func testTruncatedAndInvalidFilesStillFail() {
        // The header promises 600,000 triangles; the data holds far fewer.
        let truncated = binarySTL(count: 1_000, declared: 600_000)
        XCTAssertThrowsError(try parsePreviewModel(truncated, format: .stl, forInspector: true)) {
            XCTAssertEqual($0 as? STLMesh.ParseError, .malformed)
        }
        // A non-finite coordinate is refused whatever the size.
        var invalid = binarySTL(count: 500_001)
        withUnsafeBytes(of: Float.nan.bitPattern.littleEndian) { invalid.replaceSubrange(84 + 12..<84 + 16, with: $0) }
        XCTAssertThrowsError(try parsePreviewModel(invalid, format: .stl, forInspector: true)) {
            XCTAssertEqual($0 as? STLMesh.ParseError, .malformed)
        }
        XCTAssertThrowsError(try parsePreviewModel(Data("not a model".utf8), format: .stl, forInspector: true))
    }

    func testFilesOnDiskKeepTheDefaultLoadersLimits() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PlinthLargeSTL-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("large.stl")
        try binarySTL(count: 500_001).write(to: file)
        XCTAssertTrue(stlExceedsPrintToolLimit(at: file))
        XCTAssertThrowsError(try STLMesh.read(from: file)) { XCTAssertEqual($0 as? STLMesh.ParseError, .oversized) }
        XCTAssertThrowsError(try loadPreviewModel(from: file)) { XCTAssertEqual($0 as? STLMesh.ParseError, .oversized) }
        let model = try loadPreviewModel(from: file, forInspector: true)
        XCTAssertEqual(model.mesh.triangleCount, 500_001)
        XCTAssertNil(previewModelForTools(model))
    }

    func testOtherFormatsUseTheSharedReader() throws {
        let obj = Data("v 0 0 0\nv 10 0 0\nv 0 20 5\nf 1 2 3\n".utf8)
        let shared = try parsePreviewModel(obj, format: .obj)
        let display = try parsePreviewModel(obj, format: .obj, forInspector: true)
        XCTAssertEqual(display.format, .obj)
        XCTAssertEqual(display.mesh.vertices, shared.mesh.vertices)
    }

    func testOtherFailuresKeepTheirOwnText() {
        let url = URL(fileURLWithPath: "model.stl")
        XCTAssertTrue(previewExceedsSTLLimit(STLMesh.ParseError.oversized, url: url))
        XCTAssertFalse(previewExceedsSTLLimit(STLMesh.ParseError.malformed, url: url))
        XCTAssertFalse(previewExceedsSTLLimit(STLMesh.ParseError.oversized, url: url.deletingPathExtension().appendingPathExtension("obj")))
        XCTAssertEqual(previewFailureMessage(STLMesh.ParseError.malformed, url: url), STLMesh.ParseError.malformed.localizedDescription)
        let obj = URL(fileURLWithPath: "model.obj")
        XCTAssertEqual(previewFailureMessage(STLMesh.ParseError.oversized, url: obj), STLMesh.ParseError.oversized.localizedDescription)
    }

    private func header(_ count: UInt32) -> Data {
        var data = Data(repeating: 0, count: 80)
        withUnsafeBytes(of: count.littleEndian) { data.append(contentsOf: $0) }
        return data
    }

    func testOnlyAnExactBinaryLengthCanSupplyACount() {
        let count = 600_000
        let bytes = 84 + count * 50
        let data = header(UInt32(count))
        XCTAssertEqual(binarySTLTriangleCount(header: data, fileBytes: bytes), count)
        XCTAssertNil(binarySTLTriangleCount(header: data, fileBytes: bytes - 1))
        XCTAssertNil(binarySTLTriangleCount(header: data, fileBytes: bytes + 1))
        XCTAssertNil(binarySTLTriangleCount(header: data.dropLast(), fileBytes: bytes))
        XCTAssertNil(binarySTLTriangleCount(header: header(.max), fileBytes: bytes))
        XCTAssertNil(binarySTLTriangleCount(header: header(0), fileBytes: 84))
    }

    func testPrintToolPreflightUsesTheLibraryLimitsOnlyForSTLs() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".STL")
        let other = url.deletingPathExtension().appendingPathExtension("obj")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: other)
        }
        let count = STLMesh.maximumTriangles
        try header(UInt32(count)).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(84 + 50 * count))
        XCTAssertFalse(stlExceedsPrintToolLimit(at: url))
        try file.truncate(atOffset: UInt64(84 + 50 * (count + 1)))
        XCTAssertFalse(stlExceedsPrintToolLimit(at: url), "a mismatched length must go to the normal reader")
        try file.truncate(atOffset: UInt64(STLMesh.maximumBytes + 1))
        try file.close()
        XCTAssertTrue(stlExceedsPrintToolLimit(at: url))
        XCTAssertThrowsError(try loadPreviewModel(from: url, forInspector: true)) {
            XCTAssertEqual($0 as? STLMesh.ParseError, .oversized)
        }
        try FileManager.default.moveItem(at: url, to: other)
        XCTAssertFalse(stlExceedsPrintToolLimit(at: other))
    }
}
