import XCTest
@testable import Plinth

final class WorkbenchUploadTests: XCTestCase {
    func testEveryListedFileNeedsAStringName() {
        let good = ["name": "Hook"]
        let blank = ["name": "  \n ", "publicFileServiceId": "protected"]
        XCTAssertTrue(slantFileNamePageIsReadable(["data": [good, blank]]))
        XCTAssertNil(slantUploadNameConflict(name: "Clip", files: [Record(values: blank)]))
        XCTAssertNotNil(uploadProtectedFiles([Record(values: blank)])["protected"])
        for bad in [["fileName": "Clip"], ["name": NSNull()], ["name": 1]] as [[String: Any]] {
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

    func testConfirmFailuresIncludeRefusalsAfterAManualPUT() {
        let body = ["filePlaceholder": ["publicFileServiceId": " original "]]
        let refusal = APIError.http(status: 422, body: "", retryAfter: nil, rateLimitReset: nil)
        let errors: [Error] = [refusal, URLError(.timedOut), StudioError("No ID")]
        for error in errors {
            var cleared: [String] = []
            let note = workbenchConfirmFailureNote(error, body: body) {
                cleared.append($0)
                return workbenchUnlinkedNote(modelNames: ["Clip", "Hook"], saved: false)
            }
            XCTAssertEqual(cleared, ["original"])
            for word in ["Clip", "Hook", "storage upload", "free disk space", "Old links"] {
                XCTAssertTrue(note.contains(word), note)
            }
            XCTAssertFalse(note.contains("nothing changed"))
        }
        XCTAssertNil(workbenchUnlinkedNote(modelNames: [], saved: true))
        XCTAssertFalse(activityDetail(for: UploadWouldOverwriteExistingFile(fileID: "f", fileName: "Private")).contains("Private"))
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
        assertSourceContains(send, "if upload == .confirm { uploadNote = workbenchConfirmFailureNote(error, body: request.body) { id in store.noteUnconfirmedWorkbenchFile(id)",
                             "even a refused confirm can leave a linked file changed")
        assertSourceOrder(send, "applyFileBookkeeping(after: request, reply: replyObject)", before: "guard !Task.isCancelled else { return } responseData = response.data",
                          "a confirmed file is unlinked before presenting its response")
        assertSourceCount(send, post, 1, "no automatic retry")
    }
}
