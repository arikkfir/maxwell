import XCTest
@testable import MaxwellWire

final class ContactBookTests: XCTestCase {
    private let book = ContactBook(contacts: [
        Contact(name: "Zoë Quinn", number: "+972 54-123-4567", label: .mobile),
        Contact(name: "Adam Levi", number: "03-555-0100", label: .work),
        Contact(name: "Adam Levi", number: "054 765 4321", label: .mobile),
    ])

    func testContactsAreSortedByNameThenNumber() {
        XCTAssertEqual(book.contacts.map(\.number), ["03-555-0100", "054 765 4321", "+972 54-123-4567"])
    }

    func testSearchByNameIgnoresCaseAndAccents() {
        XCTAssertEqual(book.search("zoe").map(\.name), ["Zoë Quinn"])
        XCTAssertEqual(book.search(" adam ").count, 2)
    }

    func testSearchByDigitsIgnoresTheNumbersPunctuation() {
        XCTAssertEqual(book.search("5550").map(\.number), ["03-555-0100"])
        XCTAssertEqual(book.search("").count, 3)
        XCTAssertEqual(book.search("nobody"), [])
        XCTAssertEqual(book.search("adam 5"), [])
    }

    func testNameForNumberMatchesAcrossPrefixes() {
        XCTAssertEqual(book.name(forNumber: "0541234567"), "Zoë Quinn")
        XCTAssertEqual(book.name(forNumber: "+972547654321"), "Adam Levi")
        XCTAssertNil(book.name(forNumber: "+972541111111"))
        XCTAssertNil(book.name(forNumber: "4567"))
        XCTAssertNil(book.name(forNumber: ""))
    }

    func testNameForNumberSkipsAContactWithoutAName() {
        let unnamedBook = ContactBook(contacts: [Contact(name: "", number: "054-123-4567", label: .mobile)])
        XCTAssertNil(unnamedBook.name(forNumber: "0541234567"))
    }

    func testDialableNumber() {
        XCTAssertEqual(ContactBook.dialableNumber("+972 (54) 123-4567"), "+972541234567")
        XCTAssertEqual(ContactBook.dialableNumber("*100#"), "*100#")
        XCTAssertNil(ContactBook.dialableNumber("adam"))
        XCTAssertNil(ContactBook.dialableNumber("12+3"))
        XCTAssertNil(ContactBook.dialableNumber("+"))
        XCTAssertNil(ContactBook.dialableNumber(""))
    }

    func testNumberFromPhoneLink() {
        XCTAssertEqual(ContactBook.number(fromPhoneLink: "tel:+972-54-123-4567"), "+972541234567")
        XCTAssertEqual(ContactBook.number(fromPhoneLink: "TEL://03%20555%200100"), "035550100")
        XCTAssertEqual(ContactBook.number(fromPhoneLink: "tel:5550100;ext=12"), "5550100")
        XCTAssertNil(ContactBook.number(fromPhoneLink: "tel:"))
        XCTAssertNil(ContactBook.number(fromPhoneLink: "tel:adam"))
        XCTAssertNil(ContactBook.number(fromPhoneLink: "sms:5550100"))
    }
}
