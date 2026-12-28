import CryptoKit
import Foundation
import Testing
@testable import QuickbarCore

@Suite struct TextCipherTests {
    private let key = SymmetricKey(size: .bits256)
    private var cipher: TextCipher { TextCipher(key: key) }

    private func capture(_ kind: ClipKind, _ text: String, png: Data? = nil, rich: Data? = nil) -> Capture {
        Capture(kind: kind, text: text, richText: rich, imagePNG: png, sourceBundleID: nil)
    }

    @Test func roundTripsAndHidesTheValue() throws {
        for text in ["", "hunter2-marker", String(repeating: "é", count: 100_000)] {
            let data = Data(text.utf8)
            let sealed = try cipher.seal(data, for: .text)
            #expect(try cipher.open(sealed, for: .text) == data)
            #expect(sealed != data)
            if !data.isEmpty { #expect(sealed.range(of: data.prefix(14)) == nil) }
            // A fresh nonce each time, so equal values do not look equal.
            #expect(try cipher.seal(data, for: .text) != sealed)
        }
    }

    @Test func rejectsOtherColumnsKeysAndChangedBytes() throws {
        var sealed = try cipher.seal(Data("secret".utf8), for: .text)
        #expect(throws: (any Error).self) { try cipher.open(sealed, for: .richText) }
        #expect(throws: (any Error).self) { try cipher.open(sealed, for: .imageText) }
        #expect(throws: (any Error).self) {
            try TextCipher(key: SymmetricKey(size: .bits256)).open(sealed, for: .text)
        }
        #expect(throws: (any Error).self) { try cipher.open(Data(), for: .text) }
        sealed[sealed.count - 1] ^= 1
        #expect(throws: (any Error).self) { try cipher.open(sealed, for: .text) }
    }

    @Test func digestIsKeyedAndCoversKindTextAndImage() {
        let base = cipher.digest(capture(.text, "ab"))
        #expect(base == cipher.digest(capture(.text, "ab", rich: Data("x".utf8))))
        #expect(base != cipher.digest(capture(.link, "ab")))
        #expect(base != TextCipher(key: SymmetricKey(size: .bits256)).digest(capture(.text, "ab")))
        // Text and image must not run into each other.
        #expect(cipher.digest(capture(.image, "ab", png: Data("c".utf8)))
            != cipher.digest(capture(.image, "a", png: Data("bc".utf8))))
        #expect(!base.elementsEqual(SHA256.hash(data: Data("ab".utf8))))
        // Not made with the key itself, or with the key that encrypts.
        #expect(!base.elementsEqual(HMAC<SHA256>.authenticationCode(for: Data("ab".utf8), using: key)))
    }
}
