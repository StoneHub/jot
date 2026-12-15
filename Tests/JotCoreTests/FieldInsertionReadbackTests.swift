import ApplicationServices
import XCTest
@testable import JotCore

final class FieldInsertionReadbackTests: XCTestCase {
    func testExactUTF16ReplacementAndUnexpectedEdit() {
        let before = FieldInsertionSnapshot(value: "A😀 note", selection: NSRange(location: 1, length: 2))

        let inserted = FieldInsertionSnapshot(value: "Anew note", selection: NSRange(location: 4, length: 0))
        XCTAssertEqual(FieldInsertionReadback.compare(before, inserted, inserted: "new", requireValue: true), .verified)
        let edit = FieldInsertionSnapshot(value: "A😀 changed", selection: NSRange(location: 1, length: 2))
        XCTAssertEqual(FieldInsertionReadback.compare(before, edit, inserted: "new", requireValue: true), .changed)
    }

    func testVSCodeBlankEditorReplacesPlaceholderOnlyOnExactTypedReadback() {
        let text = "one 😀"
        let before = FieldInsertionSnapshot(value: "\n", selection: NSRange(location: 0, length: 0))
        let caret = NSRange(location: text.utf16.count, length: 0)
        let after = FieldInsertionSnapshot(value: text, selection: caret)
        XCTAssertEqual(FieldInsertionReadback.compare(before, after, inserted: text, vsCodeTyping: true), .verified)
        XCTAssertEqual(FieldInsertionReadback.compare(before, after, inserted: text), .changed)
        XCTAssertEqual(FieldInsertionReadback.compare(before, after, inserted: text, requireValue: true, vsCodeTyping: true), .changed)
        for other in [FieldInsertionSnapshot(value: text, selection: nil),
                      FieldInsertionSnapshot(value: text, selection: NSRange(location: 2, length: 0)),
                      FieldInsertionSnapshot(value: "one", selection: caret)] {
            XCTAssertEqual(FieldInsertionReadback.compare(before, other, inserted: text, vsCodeTyping: true), .changed)
        }
        let draft = FieldInsertionSnapshot(value: " \n", selection: before.selection)
        XCTAssertEqual(FieldInsertionReadback.compare(draft, after, inserted: text, vsCodeTyping: true), .changed)
    }

    func testMissingReadbackCannotVerifySelectionRewrite() {
        let before = FieldInsertionSnapshot(value: nil, selection: NSRange(location: 0, length: 0))

        let after = FieldInsertionSnapshot(value: nil, selection: NSRange(location: 3, length: 0))
        XCTAssertEqual(FieldInsertionReadback.compare(before, after, inserted: "new"), .verified)
        XCTAssertEqual(FieldInsertionReadback.compare(before, after, inserted: "new", requireValue: true), .unknown)
    }

    func testAmbiguousWriteNeverDispatchesTextAgain() {
        XCTAssertFalse(FieldInsertionReadback.unknown.allowsAccessibilityRetry(after: .success))

        XCTAssertFalse(FieldInsertionReadback.unknown.allowsAccessibilityRetry(after: .cannotComplete))
        XCTAssertFalse(FieldInsertionReadback.unchanged.allowsAccessibilityRetry(after: .cannotComplete))
        XCTAssertFalse(FieldInsertionReadback.changed.allowsAccessibilityRetry(after: .attributeUnsupported))
        XCTAssertFalse(FieldInsertionReadback.verified.allowsAccessibilityRetry(after: .success))
        XCTAssertTrue(FieldInsertionReadback.unchanged.allowsAccessibilityRetry(after: .success))
        XCTAssertTrue(FieldInsertionReadback.unknown.allowsAccessibilityRetry(after: .attributeUnsupported))
    }
}
