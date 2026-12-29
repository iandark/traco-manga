import Foundation

extension DecoderError {
    /// Why a file or a page did not open.
    var text: String {
        switch self {
        case .damaged: String(localized: "The file is damaged.")
        case .password: String(localized: "The file is protected by a password.")
        case .noPage: String(localized: "The page does not exist or has no size.")
        case .empty: String(localized: "No images found.")
        case .unrecognizedFormat: String(localized: "Unrecognized format.")
        case .tooManyImages: String(localized: "The file has too many images.")
        case .tooManyEntries: String(localized: "The file has too many entries.")
        case .tooLargeExtracted: String(localized: "The file is too large once extracted.")
        case .tooBig: String(localized: "The file is larger than Traçô can open.")
        case .cannotWrite: String(localized: "Could not write to the disk. Check the free space.")
        case .stopped: String(localized: "It needs more memory than is allowed.")
        case .tooSlow: String(localized: "It took too long to open.")
        case .unprotected, .cancelled, .notOpen: String(localized: "The service that opens files failed.")
        }
    }
}
