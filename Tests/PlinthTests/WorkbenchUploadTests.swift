import XCTest
@testable import Plinth

final class WorkbenchUploadTests: XCTestCase {
    func testEveryListedFileNeedsAUsableName() {
        let good = ["name": "Hook"]
        for bad in [["name": "  \n "], ["fileName": "Clip"], ["name": NSNull()], ["name": 1]] as [[String: Any]] {
            XCTAssertFalse(slantFileNamePageIsReadable(["data": [good, bad]]))
            XCTAssertFalse(slantFileNamePageIsReadable(["data": ["files": [bad, good]]]))
        }
    }

    func testStartsCheckNamesButConfirmTakesTheOriginalPlaceholder() throws {
        let body = ["name": "Hook", "URL": "https://example.org/model.stl"]
        for upload in [WorkbenchUpload.direct, .fromURL] {
            XCTAssertEqual(try upload.nameToCheck(body), "Hook")
            XCTAssertThrowsError(try upload.nameToCheck(["name": " "]))
        }
        XCTAssertThrowsError(try WorkbenchUpload.fromURL.nameToCheck(["name": "Hook", "URL": "http://example.org/file"]))
        let confirm = WorkbenchUpload.confirm
        let placeholder: [String: Any] = ["id": 7, "publicFileServiceId": " file ", "name": "Hook"]
        let request = ["filePlaceholder": placeholder]
        XCTAssertNil(try confirm.nameToCheck(request))
        XCTAssertThrowsError(try confirm.nameToCheck(["filePlaceholder": [String: Any]()]))
        XCTAssertEqual(confirm.unconfirmedFileID(request), "file")
        XCTAssertNil(confirm.unconfirmedFileID(["filePlaceholder": ["id": 7]]))
        XCTAssertNil(WorkbenchUpload.fromURL.unconfirmedFileID(request))
        XCTAssertNil(WorkbenchUpload(rawValue: "POST /files/{publicFileId}/estimate"))
    }

    func testNoStorageLinkToAProtectedFileAndSavesNeedAnID() throws {
        let direct = WorkbenchUpload.direct
        let protected = ["f": "Hook"]
        let reply = ["filePlaceholder": ["publicFileServiceId": " f "]]
        XCTAssertThrowsError(try direct.checkReply(reply, protectedFiles: protected)) { error in
            XCTAssertEqual(error as? UploadWouldOverwriteExistingFile, .init(fileID: "f", fileName: "Hook"))
        }
        XCTAssertNoThrow(try direct.checkReply(reply, protectedFiles: [:]))
        XCTAssertThrowsError(try direct.checkReply([:], protectedFiles: [:]))
        for saving in [WorkbenchUpload.confirm, .fromURL] {
            XCTAssertThrowsError(try saving.checkReply(["id": 7], protectedFiles: [:]))
            XCTAssertNoThrow(try saving.checkReply(["publicFileServiceId": "f"], protectedFiles: protected))
        }
    }

    func testTheCheckRunsBeforeSendingAndTheGuardBeforeDisplayingTheLink() throws {
        let source = try SourceCheck.file("APIWorkbenchView.swift")
        let send = try SourceCheck.body(of: "func execute(_ request: PreparedRequest)", in: source)
        let post = "try await store.client.request("
        assertSourceOrder(send, "guard let result = await store.checkUploadName(", before: post,
                          "a failed check can't lead to a Workbench upload")
        assertSourceOrder(send, "if case .conflict(let existing, let suggested) = result.check", before: post,
                          "a Workbench upload never silently replaces a named file")
        assertSourceOrder(send, "uploadProtectedFilesAddingLibraryLinks(result.protectedFiles()", before: post,
                          "protect the fresh file list and library links")
        assertSourceOrder(send, "try upload?.checkReply(responseObject(response), protectedFiles: protectedFiles)",
                          before: "wrote = true", "a protected storage link never reaches the response view")
        assertSourceContains(send, "store.noteUnconfirmedWorkbenchFile(id)", "a lost confirm can leave a linked file changed")
        assertSourceCount(send, post, 1, "no automatic retry")
    }
}
