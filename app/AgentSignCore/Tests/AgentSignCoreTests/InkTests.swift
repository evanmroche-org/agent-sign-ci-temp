#if os(macOS)
import AppKit
import CoreText
import XCTest
@testable import AgentSignCore

final class InkTests: XCTestCase {
    /// A name with a character that draws as nothing looks the same as the name without it. So the system draws
    /// each symbol and each private character here, and one with no ink must count as hidden.
    func testACharacterWithNoInkIsHidden() {
        let font = NSFont.systemFont(ofSize: 16), size = (width: 96, height: 32)
        func picture(_ text: String) -> [UInt8] {
            var px = [UInt8](repeating: 255, count: size.width * size.height)
            px.withUnsafeMutableBytes { b in
                let c = CGContext(data: b.baseAddress, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: size.width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
                c.textPosition = CGPoint(x: 4, y: 10)
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font])), c)
            }
            return px
        }
        let plain = picture("v1.0")
        XCTAssertNotEqual(plain, picture("v1.1"))
        var drawn = 0
        for u in (UInt32(0xA1)...0xFFFF).lazy.compactMap(Unicode.Scalar.init) {
            switch u.properties.generalCategory {
            case .otherSymbol, .mathSymbol, .modifierSymbol, .otherPunctuation, .privateUse: break
            default: continue
            }
            if GitSignatureCheck.hidden(u) { continue }
            drawn += 1
            autoreleasepool { XCTAssertFalse(picture("v1.0\(u)") == plain, "U+" + String(u.value, radix: 16, uppercase: true)) }
        }
        XCTAssertGreaterThan(drawn, 5000)
    }
}
#endif
