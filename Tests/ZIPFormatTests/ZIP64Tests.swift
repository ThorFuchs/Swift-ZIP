import Foundation
import Testing
import ZIPFormat
import ZIPTestSupport

private let zip64 = ZIPReadProfile(limits: .zip64Archives, zip64: true)

private func kind(_ data: Data, profile: ZIPReadProfile = zip64) -> ZIPError.Kind? {
    do {
        let reader = try ZIPReader(data: data, profile: profile)
        for entry in reader.entries { _ = try reader.data(for: entry) }
        return nil
    } catch let error as ZIPError {
        return error.kind
    } catch {
        return nil
    }
}

private func entry(_ name: String, _ text: String, descriptor: RawEntry.Descriptor? = nil) -> RawEntry {
    var entry = RawEntry(name, Data(text.utf8))
    entry.zip64 = true
    entry.descriptor = descriptor
    return entry
}

@Suite("ZIP64 profile")
struct ZIP64Tests {
    @Test func readsZIP64Archives() throws {
        var raw = RawArchive([entry("a.txt", "first"), entry("b/c.txt", "second", descriptor: .signed)])
        raw.zip64End = true
        let reader = try ZIPReader(data: raw.build(), profile: zip64)
        #expect(reader.entries.map(\.path) == ["a.txt", "b/c.txt"])
        #expect(try reader.data(for: reader.entries[1]) == Data("second".utf8))
    }

    @Test func readsZIP64EntriesInClassicArchives() throws {
        for descriptor: RawEntry.Descriptor? in [nil, .signed, .unsigned] {
            #expect(
                kind(RawArchive([entry("a.txt", "text", descriptor: descriptor), RawEntry("b", Data())]).build()) == nil
            )
        }
    }

    @Test func defaultProfilesStillRefuseZIP64() {
        var raw = RawArchive([entry("a.txt", "text")])
        #expect(kind(raw.build(), profile: .stored) == .unsupported)
        raw.zip64End = true
        #expect(kind(raw.build(), profile: .stored) == .unsupported)
    }

    @Test func checksTheZIP64EndRecord() {
        var size = RawArchive([entry("a.txt", "text")])
        size.zip64End = true
        size.zip64RecordSizeDelta = 8
        #expect(kind(size.build()) == .corrupt)
        var count = RawArchive([entry("a.txt", "text")])
        count.zip64End = true
        count.zip64EntryCount = 2
        #expect(kind(count.build()) == .corrupt)
        var contradiction = RawArchive([entry("a.txt", "text")])
        contradiction.zip64End = true
        contradiction.entryCount = 3
        #expect(kind(contradiction.build()) == .corrupt)
        var limit = RawArchive([entry("a.txt", "text")])
        limit.zip64End = true
        limit.zip64EntryCount = 2_000_000
        #expect(kind(limit.build()) == .limitExceeded)
        // Sentinels in the end record need a ZIP64 end record.
        #expect(kind(RawArchive([RawEntry("a", Data())]).build().withEntryCountSentinel()) == .corrupt)
    }

    @Test func checksZIP64Fields() {
        var missing = RawEntry("a.txt", Data("text".utf8))
        missing.size = 0xFFFF_FFFF
        #expect(kind(RawArchive([missing]).build()) == .corrupt)
        var twice = entry("a.txt", "text")
        twice.centralExtra = extraField(1, Data(count: 24))
        #expect(kind(RawArchive([twice]).build()) == .corrupt)
        var localSize = entry("a.txt", "text")
        localSize.localSize = 3
        #expect(kind(RawArchive([localSize]).build()) == .corrupt)
        var wrong = entry("a.txt", "text", descriptor: .wrong)
        wrong.zip64 = true
        #expect(kind(RawArchive([wrong]).build()) == .corrupt)
    }

    @Test func limitsApplyToZIP64Sizes() {
        var big = entry("a.txt", "text")
        big.size = 0xFFFF_FFF0
        big.compressedSize = 0xFFFF_FFF0
        let small = ZIPReadProfile(limits: .documents, zip64: true)
        #expect(kind(RawArchive([big]).build(), profile: small) == .limitExceeded)
    }
}

extension Data {
    /// Sets the entry counts of the end record to 0xFFFF.
    fileprivate func withEntryCountSentinel() -> Data {
        var data = self
        let end = data.count - 22
        for index in 8..<12 { data[end + index] = 0xFF }
        return data
    }
}
