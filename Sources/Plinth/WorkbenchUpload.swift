import Foundation

/// Slant can reuse a file and its storage key by name. The Workbench has no Replace File review.
enum WorkbenchUpload: String {
    case fromURL = "POST /files"
    case direct = "POST /files/direct-upload"
    case confirm = "POST /files/confirm-upload"

    var warning: String {
        switch self {
        case .fromURL, .direct:
            return "Plinth will check your Slant files before sending. A matching name can overwrite a model used by existing drafts. Use Models if you want to replace a file."
        case .confirm:
            return "Send the original filePlaceholder only after uploading the bytes. If the upload changed a file, linked models may need uploading again even if Slant doesn’t confirm it."
        }
    }

    /// Confirm echoes Slant's placeholder after a separate storage PUT. Its file may already be listed.
    func nameToCheck(_ body: Any?) throws -> String? {
        let object = body as? [String: Any]
        if self == .confirm {
            guard let placeholder = object?["filePlaceholder"] as? [String: Any], !placeholder.isEmpty else {
                throw StudioError("Paste the filePlaceholder object Slant returned from direct-upload.")
            }
            return nil
        }
        guard let name = object?["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StudioError("Enter a file name.")
        }
        if self == .fromURL {
            guard let link = object?["URL"] as? String, let url = URLComponents(string: link),
                  url.scheme?.lowercased() == "https", url.host?.isEmpty == false else {
                throw StudioError("Enter an https link to the model.")
            }
        }
        return name
    }

    /// Hold back a direct-upload link to an existing file even if Slant matched a name differently.
    /// For an actual save, require the file ID before treating the write as confirmed.
    func checkReply(_ reply: [String: Any], protectedFiles: [String: String]) throws {
        if self == .direct {
            guard let placeholder = reply["filePlaceholder"] as? [String: Any],
                  uploadPlaceholderFileID(placeholder) != nil else {
                throw StudioError("Slant didn’t identify the file for this upload. Slant may have created a placeholder. Send is locked and Plinth has hidden the storage link.")
            }
            try uploadPlaceholderGuard(placeholder, protectedFiles: protectedFiles, replacing: nil)
        } else if uploadedFileID(reply) == nil {
            throw StudioError("Slant didn’t identify the uploaded file.")
        }
    }

    /// Never guess from a name, an internal numeric ID or the ID of an unrelated Workbench request.
    func unconfirmedFileID(_ body: Any?) -> String? {
        guard self == .confirm, let placeholder = (body as? [String: Any])?["filePlaceholder"] as? [String: Any] else { return nil }
        return uploadPlaceholderFileID(placeholder)
    }
}

/// A refused confirmation says nothing about the separate storage PUT. Always forget links to the
/// placeholder, including after a 4xx. Only the review sheet receives the model names.
func workbenchConfirmFailureNote(_ error: Error, body: Any?, unlink: (String) -> String?) -> String {
    let note = WorkbenchUpload.confirm.unconfirmedFileID(body).flatMap(unlink)
    let cause: String
    if case .http(let status, _, _, _)? = error as? APIError, orderMutationErrorProvesNoEffect(error, method: "POST") {
        cause = "Slant refused confirmation (HTTP \(status)). \(friendlyAPIMessage(error))"
    } else {
        cause = "\(slantUnclearReplyCause(error)). Check the file in Models before trying again."
    }
    return [cause, "The storage upload may already have changed the file.", note].compactMap { $0 }.joined(separator: " ")
}

func workbenchUnlinkedNote(modelNames: [String], saved: Bool) -> String? {
    var parts: [String] = []
    if !modelNames.isEmpty {
        let names = modelNames.prefix(3).map { "“\($0)”" }.joined(separator: ", ")
        let more = modelNames.count > 3 ? " and \(modelNames.count - 3) more" : ""
        parts.append("Plinth unlinked \(names)\(more). Upload each affected model again before using it in an order.")
    }
    if !saved {
        parts.append("Plinth couldn’t save your library. Old links may return when you reopen Plinth. Check that your Mac has free disk space.")
    }
    return parts.isEmpty ? nil : parts.joined(separator: " ")
}
