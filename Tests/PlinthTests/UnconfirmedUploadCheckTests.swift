import XCTest
@testable import Plinth

final class UnconfirmedUploadCheckTests: XCTestCase {
    func testOnlyAWellFormedIDIsKeptAndNeverTheName() {
        XCTAssertEqual(unconfirmedUploadTargetID("6f0c1a2b-77aa-4c1e-9d3e-0123456789ab", uploadName: "Bracket"),
                       "6f0c1a2b-77aa-4c1e-9d3e-0123456789ab")
        XCTAssertNil(unconfirmedUploadTargetID(nil, uploadName: "Bracket"))
        XCTAssertNil(unconfirmedUploadTargetID("", uploadName: "Bracket"))
        // A name is never taken for an ID, in any case.
        XCTAssertNil(unconfirmedUploadTargetID("Bracket", uploadName: "Bracket"))
        XCTAssertNil(unconfirmedUploadTargetID("bracket", uploadName: " Bracket "))
        // Spacing, path or query delimiters, non-ASCII and over-long values are refused.
        for bad in [".", "..", "a b", "a/b", "../x", "a?b=1", "a#b", "a%2Fb", "fïle", "a\nb", "a\u{7F}", String(repeating: "a", count: 129)] {
            XCTAssertNil(unconfirmedUploadTargetID(bad, uploadName: "Bracket"), bad)
        }
        XCTAssertNotNil(unconfirmedUploadTargetID(String(repeating: "a", count: 128), uploadName: "Bracket"))
    }

    func testAReplyMatchesOnlyByItsExactFileServiceID() {
        XCTAssertTrue(unconfirmedUploadReplyMatches(["publicFileServiceId": "file-1", "name": "Bracket"], targetID: "file-1"))
        XCTAssertFalse(unconfirmedUploadReplyMatches(["publicFileServiceId": "file-2"], targetID: "file-1"))
        XCTAssertFalse(unconfirmedUploadReplyMatches(["publicFileServiceId": "FILE-1"], targetID: "file-1"))
        XCTAssertFalse(unconfirmedUploadReplyMatches(["publicFileServiceId": " file-1"], targetID: "file-1"))
        // Never another key or the name.
        XCTAssertFalse(unconfirmedUploadReplyMatches(["publicId": "file-1"], targetID: "file-1"))
        XCTAssertFalse(unconfirmedUploadReplyMatches(["id": "file-1"], targetID: "file-1"))
        XCTAssertFalse(unconfirmedUploadReplyMatches(["name": "file-1"], targetID: "file-1"))
        XCTAssertFalse(unconfirmedUploadReplyMatches(["publicFileServiceId": 1], targetID: "1"))
        XCTAssertFalse(unconfirmedUploadReplyMatches([:], targetID: ""))
        XCTAssertFalse(unconfirmedUploadReplyMatches(["publicFileServiceId": ""], targetID: ""))
    }

    func testShowUploadFindsOnlyTheExactListedFile() {
        let files = [Record(values: ["name": "file-1"]), Record(values: ["publicId": "file-1"]),
                     Record(values: ["publicFileServiceId": "file-9", "name": "Bracket"])]
        XCTAssertNil(unconfirmedUploadListedRecord(files, targetID: "file-1"))
        XCTAssertEqual(unconfirmedUploadListedRecord(files, targetID: "file-9")?.id, "file-9")
        XCTAssertNil(unconfirmedUploadListedRecord(files, targetID: ""))
    }

    func testAFoundFileIsSelectedOnlyForTheLatestCheckOfTheSameModelAndAccount() {
        let model = UUID()
        func select(selected: UUID? = nil, attempt: Int = 2, generation: Int = 5, target: String? = "file-1") -> Bool {
            unconfirmedUploadCheckShouldSelect(selectedLocalID: selected ?? model, modelID: model, attempt: attempt, latestAttempt: 2,
                                               generation: generation, currentGeneration: 5, targetNow: target, checkedTarget: "file-1")
        }
        XCTAssertTrue(select())
        XCTAssertFalse(select(selected: UUID()), "the seller selected something else meanwhile")
        XCTAssertFalse(select(attempt: 1), "a later check is running")
        XCTAssertFalse(select(generation: 4), "the key changed")
        XCTAssertFalse(select(target: nil), "the target was forgotten")
        XCTAssertFalse(select(target: "file-2"), "another unclear upload replaced the target")
        XCTAssertFalse(unconfirmedUploadCheckShouldSelect(selectedLocalID: nil, modelID: model, attempt: 1, latestAttempt: 1,
                                                          generation: 1, currentGeneration: 1, targetNow: "f", checkedTarget: "f"))
    }

    func testFailureCopyKeepsTheUploadUnconfirmedAndNeverSuggestsADuplicate() {
        let notFound = unconfirmedUploadCheckFailureMessage(APIError.http(status: 404, body: "", retryAfter: nil, rateLimitReset: nil))
        XCTAssertEqual(notFound, unconfirmedUploadNotFoundMessage)
        XCTAssertEqual(unconfirmedUploadCheckFailureMessage(UnconfirmedUploadCheckMismatch()), unconfirmedUploadNotFoundMessage)
        XCTAssertEqual(unconfirmedUploadCheckFailureMessage(
            APIError.http(status: 400, body: #"{"message":"File not found."}"#, retryAfter: nil, rateLimitReset: nil)),
                       unconfirmedUploadNotFoundMessage)
        XCTAssertTrue(notFound.contains("Check Upload again"))
        let other = unconfirmedUploadCheckFailureMessage(URLError(.timedOut))
        XCTAssertTrue(other.contains("still unconfirmed"))
        XCTAssertTrue(other.contains("before you upload again"))
    }

    func testStatusAndBadgeNeverSayReadyToUploadWhileUnconfirmed() {
        XCTAssertEqual(uploadUnconfirmedStatus(hasTarget: false, listed: false), uploadUnconfirmedStatusText)
        XCTAssertTrue(uploadUnconfirmedStatus(hasTarget: true, listed: false).contains("Check Upload"))
        XCTAssertTrue(uploadUnconfirmedStatus(hasTarget: true, listed: true).contains("Show Upload"))
        for text in [uploadUnconfirmedStatus(hasTarget: true, listed: false), uploadUnconfirmedStatus(hasTarget: true, listed: true)] {
            XCTAssertTrue(text.contains("last attempt"))
        }
        XCTAssertEqual(localModelUploadBadge(isLinked: false, unconfirmed: true).text, "Upload not confirmed")
        XCTAssertEqual(localModelUploadBadge(isLinked: false, unconfirmed: false).text, "Ready to upload")
        XCTAssertEqual(localModelUploadBadge(isLinked: true, unconfirmed: true).text, "Uploaded")
    }

    func testPreviousUploadNoteDependsOnLiveTargetsAndPublicID() throws {
        let model = LocalModel(name: "Bracket", filePath: "local.stl")
        let record = Record(values: ["publicFileServiceId": "file-1"])
        let targets = [model.id: "file-1"]
        let note = try XCTUnwrap(unconfirmedUploadShownNote(file: record, targets: targets, models: [model]))
        XCTAssertTrue(note.contains("isn’t linked"))
        XCTAssertNil(unconfirmedUploadShownNote(file: record, targets: [:], models: [model]))
        XCTAssertNil(unconfirmedUploadShownNote(file: record, targets: targets, models: []))
        XCTAssertNil(unconfirmedUploadShownNote(file: record, targets: [model.id: "file-2"], models: [model]))
        let fallback = Record(values: ["name": "file-1"])
        XCTAssertNil(unconfirmedUploadShownNote(file: fallback, targets: targets, models: [model]))
        XCTAssertNil(unconfirmedUploadListedRecord([fallback, record], targetID: "file-1"))
    }

    func testUnlistedPendingFilesAreProtectedUntilExplicitlyReplaced() throws {
        let targets = [UUID(): "pending", UUID(): "listed"]
        let guarded = protectingUnconfirmedUploads(["listed": "Kept"], targets: targets)
        XCTAssertEqual(guarded, ["listed": "Kept", "pending": ""])
        let placeholder = ["publicFileServiceId": "pending"]
        XCTAssertThrowsError(try uploadPlaceholderGuard(placeholder, protectedFiles: guarded, replacing: nil)) {
            XCTAssertTrue($0 is UploadWouldOverwriteExistingFile)
        }
        let allowed = uploadProtectedFilesAddingLibraryLinks(guarded, models: [], replacing: "pending")
        XCTAssertEqual(allowed, ["listed": "Kept"])
        try uploadPlaceholderGuard(placeholder, protectedFiles: allowed,
                                   replacing: UploadReplacement(fileID: "pending", fileName: "New"))
    }

    // MARK: Wiring that only a StudioStore reaches

    func testCheckUploadIsOneReadOnlyExactRead() throws {
        let store = try SourceCheck.file("StudioStore.swift")
        let check = try SourceCheck.body(of: "func checkUnconfirmedUpload(modelID: UUID) async", in: store)
        assertSourceCount(check, "client.request(", 1, "Check Upload sends one request and never retries")
        assertSourceContains(check, #"client.request("GET", path: "/files/\(encodedSegment(target))")"#,
                             "Check Upload is a read-only GET of the kept file ID, path-encoded")
        assertSourceContains(check, "await run(\"Check upload\", handlesError:", "the read goes through store.run's guards")
        assertSourceOrder(check, "guard unconfirmedUploadReplyMatches(object, targetID: target) else { throw UnconfirmedUploadCheckMismatch() }",
                          before: "files.insert(Record(values: object), at: 0)", "only the exact file is added or selected")
        assertSourceCount(check, "remoteID", 0, "a found upload is never linked to the library model")
        assertSourceCount(check, "unconfirmedUploadModelIDs.remove", 0, "a found file never confirms the upload")
        assertSourceCount(check, "saveModels", 0, "nothing is saved")
        let show = try SourceCheck.body(of: "func showUnconfirmedUpload(modelID: UUID)", in: store)
        assertSourceOrder(show, "unconfirmedUploadListedRecord(files, targetID: target) != nil",
                          before: "fileID = target", "Show Upload checks the actual public ID before changing selection")
        assertSourceLacks(show, "client.", "Show Upload is local only")
        assertSourceLacks(show, "remoteID", "Show Upload never links the file")
    }

    func testTargetsAreKeptOnlyForUnclearNewUploadsAndForgottenWithTheAccount() throws {
        let store = try SourceCheck.file("StudioStore.swift")
        let upload = try SourceCheck.body(of: "func uploadModel(id: UUID, as uploadName: String, replacing: UploadReplacement?,", in: store)
        assertSourceContains(upload, """
            if uploadOutcomeUnknown(stage: failedStage, error: error) {
                unconfirmedUploadModelIDs.insert(capturedID)
                unconfirmedUploadTargets[capturedID] = replacing == nil
                    ? unconfirmedUploadTargetID(target.value, uploadName: capturedName) : nil
            """, "only a non-replacement unclear confirm keeps a checked ID; another unclear attempt replaces it")
        assertSourceOrder(upload, "noteLibraryFilesChanged([offered])", before: "unconfirmedUploadTargets[capturedID] = replacing == nil",
                          "the new target survives the changed-files note")
        assertSourceContains(upload, "if replacing != nil { unconfirmedUploadTargets[capturedID] = nil",
                             "a Replace File forgets the model's target")
        assertSourceContains(upload, """
            let protectedFiles = protectingUnconfirmedUploads(protectedFiles, targets: unconfirmedUploadTargets)
            let guarded = uploadProtectedFilesAddingLibraryLinks(protectedFiles, models: localModels, replacing: replacing?.fileID)
            """, "the pre-PUT guard also protects unlisted files after a timeout")
        let setter = try SourceCheck.body(of: "var unconfirmedUploadModelIDs: Set<UUID> = []", in: store)
        assertSourceContains(setter, "unconfirmedUploadTargets.filter { unconfirmedUploadModelIDs.contains($0.key) }",
                             "a confirmed upload drops the old check target")
        let reset = try SourceCheck.body(of: "private func clearLoadedAccountDataKeepingCredentials()", in: store)
        assertSourceContains(reset, "unconfirmedUploadTargets = [:] unconfirmedUploadCheckAttempt += 1",
                             "Disconnect and a key change forget every target and drop a check in flight")
        let changed = try SourceCheck.body(of: "private func noteLibraryFilesChanged(_ fileIDs: Set<String>)", in: store)
        assertSourceContains(changed, "unconfirmedUploadTargets.filter { !ids.contains($0.value) }",
                             "a target whose file changed this session is forgotten")
    }
}
