import Foundation

// Check Upload (Models): after a Models upload that wasn't a Replace File and whose `confirm-upload` got no clear
// answer (a timeout, 5xx, transport error or unreadable reply), Slant may still have kept the file. The
// `publicFileServiceId` Slant offered in that upload's `filePlaceholder` names the file it would have stored it in, so
// Plinth keeps that ID for the model (`StudioStore.unconfirmedUploadTargets`, memory only, forgotten on Disconnect or a
// key change) and the seller can look for exactly that file: one read-only `GET /files/{id}` per press, never polled
// or retried. A match only selects that cloud file for inspection: nothing is linked, the local model stays
// unconfirmed, and nothing is uploaded. Never matched by name.

/// The longest file ID Check Upload will send in a path.
let unconfirmedUploadTargetMaxLength = 128

/// The file ID to keep for Check Upload from the placeholder's `publicFileServiceId` (already trimmed by
/// `uploadPlaceholderFileID`), else nil. Only printable ASCII without spacing or URL delimiters, at most
/// `unconfirmedUploadTargetMaxLength` characters, and never the upload's own name (a name is never an ID here).
func unconfirmedUploadTargetID(_ raw: String?, uploadName: String) -> String? {
    guard let raw, !raw.isEmpty, raw != ".", raw != "..", raw.utf8.count <= unconfirmedUploadTargetMaxLength else { return nil }
    let refused: Set<Character> = ["/", "\\", "?", "#", "%", "\"", "'", "<", ">", "`", "{", "}", "|", "^", "[", "]"]
    for scalar in raw.unicodeScalars {
        guard scalar.isASCII, scalar.value > 0x20, scalar.value < 0x7F else { return nil }
        if refused.contains(Character(scalar)) { return nil }
    }
    let name = uploadName.trimmingCharacters(in: .whitespacesAndNewlines)
    if !name.isEmpty, raw.caseInsensitiveCompare(name) == .orderedSame { return nil }
    return raw
}

/// True only when Slant's reply to `GET /files/{id}` is that exact file: its `publicFileServiceId` is a string equal to
/// `targetID`. Never `publicId`, `id` or the name.
func unconfirmedUploadReplyMatches(_ object: [String: Any], targetID: String) -> Bool {
    guard !targetID.isEmpty, let id = object["publicFileServiceId"] as? String else { return false }
    return id == targetID
}

/// The loaded cloud file whose own `publicFileServiceId` is exactly `targetID`, for Show Upload (no request).
func unconfirmedUploadListedRecord(_ files: [Record], targetID: String) -> Record? {
    // Model selection also uses Record.id. Never show a row with an ID that fell back to its name.
    guard let file = files.first(where: { $0.id == targetID }),
          unconfirmedUploadReplyMatches(file.values, targetID: targetID) else { return nil }
    return file
}

/// Whether a Check Upload that found its file may select it: only while the seller still has the same local model
/// selected, this is the latest check, the account is unchanged and the model still has that target.
func unconfirmedUploadCheckShouldSelect(selectedLocalID: UUID?, modelID: UUID, attempt: Int, latestAttempt: Int,
                                        generation: Int, currentGeneration: Int, targetNow: String?, checkedTarget: String) -> Bool {
    selectedLocalID == modelID && attempt == latestAttempt && generation == currentGeneration && targetNow == checkedTarget
}

/// A later new upload must not overwrite a file still missing from the list. A chosen replacement is
/// excluded afterwards by uploadProtectedFilesAddingLibraryLinks. Never guess the remote name.
func protectingUnconfirmedUploads(_ listed: [String: String], targets: [UUID: String]) -> [String: String] {
    var protected = listed
    for id in targets.values where protected[id] == nil { protected[id] = "" }
    return protected
}

/// Slant's reply named another file (or none).
struct UnconfirmedUploadCheckMismatch: LocalizedError {
    var errorDescription: String? { unconfirmedUploadNotFoundMessage }
}

let unconfirmedUploadNotFoundMessage = "Slant hasn’t returned this file yet. Wait a minute and use Check Upload again, or Refresh to look for it in Uploaded to Slant."

/// Check Upload's failure copy: not found (404, or a 400 saying so) gets the guidance above; anything else says the
/// check didn't work and the model is still unconfirmed. Nothing was uploaded either way.
func unconfirmedUploadCheckFailureMessage(_ error: Error) -> String {
    if error is UnconfirmedUploadCheckMismatch { return unconfirmedUploadNotFoundMessage }
    if case .http(let status, let body, _, _)? = error as? APIError {
        if status == 404 { return unconfirmedUploadNotFoundMessage }
        if status == 400, let message = shortAPIMessage(from: body), message.lowercased().contains("not found") {
            return unconfirmedUploadNotFoundMessage
        }
    }
    return "\(friendlyAPIMessage(error)) The upload is still unconfirmed. Use Check Upload before you upload again."
}

/// The next-action bar's line for a model whose upload Slant didn't confirm. `hasTarget`: Plinth kept the file ID
/// Slant offered. `listed`: that exact file is in the loaded Slant files.
func uploadUnconfirmedStatus(hasTarget: Bool, listed: Bool) -> String {
    guard hasTarget else { return uploadUnconfirmedStatusText }
    if listed {
        return "Slant lists the file from your last attempt. Choose Show Upload to check it. Uploading again could create a duplicate."
    }
    return "Slant may have saved this file. Use Check Upload to look for your last attempt before uploading again."
}

/// The library row's upload badge: "Not confirmed" (a warning) while an unlinked model's last upload is unclear,
/// never "Ready to upload".
func localModelUploadBadge(isLinked: Bool, unconfirmed: Bool) -> (text: String, tone: StudioBadge.Tone) {
    if isLinked { return ("Uploaded", .success) }
    if unconfirmed { return ("Upload not confirmed", .warning) }
    return ("Ready to upload", .neutral)
}

/// Derive this from the current account and targets so a later replacement, rename or disconnect
/// cannot leave a stale note attached to a cloud file.
func unconfirmedUploadShownNote(file: Record?, targets: [UUID: String], models: [LocalModel]) -> String? {
    guard let file, !targets.isEmpty, unconfirmedUploadReplyMatches(file.values, targetID: file.id),
          let model = models.first(where: { targets[$0.id] == file.id && $0.remoteID != file.id }) else { return nil }
    return "This file isn’t linked to “\(model.name)” on this Mac. Check its dimensions before requesting an estimate."
}
