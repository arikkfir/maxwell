import Foundation

/// Contact is one phone number of one of the phone's contacts, as the agent sends it.
public struct Contact: Equatable {
    /// What kind of number it is, as the phone labels it.
    public enum Label: UInt8 {
        case other = 0
        case home = 1
        case mobile = 2
        case work = 3
    }

    public let name: String
    public let number: String
    public let label: Label

    public init(name: String, number: String, label: Label) {
        self.name = name
        self.number = number
        self.label = label
    }
}

/// ContactBook is the phone's contacts on the Mac. The dial window searches it, and the ringing
/// banner asks it who a number belongs to. It is apart from the windows so that tests can check
/// its matching.
public struct ContactBook {
    // Numbers of one line differ in their prefix (+972 54…, 054…), never in their last digits.
    private static let matchedTrailingDigitCount = 9
    private static let matchedMinimumDigitCount = 7

    public let contacts: [Contact]

    public init(contacts: [Contact] = []) {
        self.contacts = contacts.sorted {
            let nameOrder = $0.name.localizedCaseInsensitiveCompare($1.name)
            return nameOrder == .orderedSame ? $0.number < $1.number : nameOrder == .orderedAscending
        }
    }

    /// The contacts whose name holds the query, or whose number holds the digits of a query
    /// without letters. An empty query matches all.
    public func search(_ query: String) -> [Contact] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespaces)
        guard !trimmedQuery.isEmpty else { return contacts }
        // A query with letters is a name: its digits alone would match numbers that have nothing to do with it.
        let queryDigits = trimmedQuery.contains(where: \.isLetter) ? "" : Self.digits(of: trimmedQuery)
        return contacts.filter { contact in
            contact.name.range(of: trimmedQuery, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || (!queryDigits.isEmpty && Self.digits(of: contact.number).contains(queryDigits))
        }
    }

    /// The name of the contact a number belongs to, or nil when no contact with a name has it.
    public func name(forNumber number: String) -> String? {
        let digits = Self.digits(of: number)
        guard digits.count >= Self.matchedMinimumDigitCount else { return nil }
        let trailingDigits = digits.suffix(Self.matchedTrailingDigitCount)
        return contacts.first { contact in
            let contactDigits = Self.digits(of: contact.number)
            return !contact.name.isEmpty && contactDigits.count >= Self.matchedMinimumDigitCount
                && contactDigits.suffix(Self.matchedTrailingDigitCount) == trailingDigits
        }?.name
    }

    /// The query as a number to dial, or nil when it holds anything a dialler would not accept.
    public static func dialableNumber(_ query: String) -> String? {
        let number = query.filter { !" ().-".contains($0) }
        let symbols = number.hasPrefix("+") ? number.dropFirst() : Substring(number)
        guard !symbols.isEmpty, symbols.count <= 40, symbols.allSatisfy({ "0123456789*#,;".contains($0) }) else {
            return nil
        }
        return number
    }

    /// The number of a phone number link (tel:), or nil when the link is of another kind or holds
    /// no number to dial. A link's parameters, after its first semicolon, are left out.
    public static func number(fromPhoneLink link: String) -> String? {
        let scheme = "tel:"
        guard link.lowercased().hasPrefix(scheme) else { return nil }
        let subscriber = link.dropFirst(scheme.count).drop(while: { $0 == "/" }).prefix(while: { $0 != ";" })
        return dialableNumber(subscriber.removingPercentEncoding ?? String(subscriber))
    }

    private static func digits(of text: String) -> String {
        text.filter { $0.isASCII && $0.isNumber }
    }
}
