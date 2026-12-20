import Foundation

/// A modification time as ZIP stores it: local time, to two seconds, 1980–2107.
public struct ZIPDOSDateTime: Sendable, Hashable {
    /// Hours, minutes and seconds / 2, packed.
    public var time: UInt16
    /// Years since 1980, month and day, packed.
    public var date: UInt16

    /// Creates a value from its packed fields.
    public init(time: UInt16, date: UInt16) {
        self.time = time
        self.date = date
    }

    /// 1 January 1980, 00:00: the fixed time of deterministic archives.
    public static let epoch = ZIPDOSDateTime(time: 0, date: 0x0021)

    /// `date` in `timeZone`, clamped to the range ZIP can store.
    public init(_ date: Date, in timeZone: TimeZone = .current) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = min(max((parts.year ?? 1980) - 1980, 0), 127)
        let hour: Int = parts.hour ?? 0
        let minute: Int = parts.minute ?? 0
        let second: Int = parts.second ?? 0
        let month: Int = parts.month ?? 1
        let day: Int = parts.day ?? 1
        self.time = UInt16(hour << 11 | minute << 5 | second / 2)
        self.date = UInt16(year << 9 | month << 5 | day)
    }

    /// The moment in `timeZone`, or `nil` if the fields are not a valid date.
    public func date(in timeZone: TimeZone = .current) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var parts = DateComponents()
        parts.year = Int(date >> 9) + 1980
        parts.month = Int(date >> 5 & 0xF)
        parts.day = Int(date & 0x1F)
        parts.hour = Int(time >> 11)
        parts.minute = Int(time >> 5 & 0x3F)
        parts.second = Int(time & 0x1F) * 2
        guard (1...12).contains(parts.month!), (1...31).contains(parts.day!) else { return nil }
        return calendar.date(from: parts)
    }
}
