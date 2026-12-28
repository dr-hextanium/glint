import Foundation

public enum ClipKind: String, Sendable {
    case text, link, image, file, color
}

/// One entry of the clipboard history.
public struct ClipboardItem: Identifiable, Sendable {
    public let id: Int64
    public let kind: ClipKind
    public var text: String
    public var richText: Data?
    /// The name of a PNG file in the store's `imageFolder`.
    public var imageFile: String?
    /// In pixels.
    public var imageSize: CGSize?
    /// Of the image if there is one, else of the text.
    public var byteCount: Int
    public var sourceBundleID: String?
    public var firstCopied: Date
    public var lastCopied: Date
    public var copyCount: Int
    public var pinned: Bool
    /// Text found in the image. Nil until someone looked for it.
    public var imageText: String?
}

/// What was on the pasteboard at one copy.
public struct Capture: Sendable {
    public let kind: ClipKind
    public let text: String
    public let richText: Data?
    public let imagePNG: Data?
    public let sourceBundleID: String?

    public init(kind: ClipKind, text: String, richText: Data?, imagePNG: Data?, sourceBundleID: String?) {
        self.kind = kind
        self.text = text
        self.richText = richText
        self.imagePNG = imagePNG
        self.sourceBundleID = sourceBundleID
    }
}
