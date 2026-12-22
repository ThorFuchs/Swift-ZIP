import Foundation
import Testing
import ZIPDeflate
import ZIPFormat
import ZIPTestSupport

/// An archive that grows between reads.
private actor GrowingSource: ZIPAsyncByteSource {
    private let archive: Data
    private var length = 0
    /// Bytes served from the archive so far.
    private(set) var served = 0

    init(_ archive: Data) { self.archive = archive }

    var count: UInt64 { UInt64(length) }
    func grow(to length: Int) { self.length = min(length, archive.count) }
    func read(at offset: UInt64, length: Int) throws -> Data {
        let data = try ZIPDataSource(archive.prefix(self.length)).read(at: offset, length: length)
        served += data.count
        return data
    }
}

private struct SinkFailure: Error {}

private actor Recorder {
    var finished: [String: Data] = [:]
    var completed: [ZIPCompletedEntry] = []
    var aborted: [String] = []
    var made = 0
    var largest = 0
    var refuses: String?

    func refuse(_ path: String) { refuses = path }
    func make(_ entry: ZIPLocalEntry) -> any ZIPAsyncEntrySink {
        made += 1
        return Sink(path: entry.path, recorder: self)
    }
    func saw(_ count: Int) { largest = max(largest, count) }
    func finish(_ entry: ZIPCompletedEntry, _ data: Data) throws {
        if entry.entry.path == refuses { throw SinkFailure() }
        finished[entry.entry.path] = data
        completed.append(entry)
    }
    func abort(_ path: String) { aborted.append(path) }

    actor Sink: ZIPAsyncEntrySink {
        let path: String
        let recorder: Recorder
        var data = Data()
        init(path: String, recorder: Recorder) {
            self.path = path
            self.recorder = recorder
        }
        func write(_ bytes: Data) async throws {
            data.append(bytes)
            await recorder.saw(bytes.count)
        }
        func finish(_ entry: ZIPCompletedEntry) async throws { try await recorder.finish(entry, data) }
        func abort() async throws { await recorder.abort(path) }
    }
}

@Suite("Growing archives, asynchronously")
struct AsyncGrowingReaderTests {
    let text = Data(String(repeating: "Ein Satz im Export, der weiter wächst. ", count: 20_000).utf8)
    let noise = PatternSource(count: 400_000, seed: 5)

    func archive() throws -> Data {
        let output = ZIPDataOutput()
        let writer = ZIPStreamWriter(to: output, options: .storeAndDeflate)
        try writer.add(.file("mimetype", Data("application/epub+zip".utf8)))
        try writer.addFile("export/chat.json", from: ZIPDataSource(text), method: .deflate)
        try writer.addFile("export/media.bin", from: noise, method: .deflate)
        try writer.add(.file("export/stored.bin", noise.bytes))
        try writer.add(.directory("leer"))
        try writer.finish()
        return output.data
    }

    @Test func readsEntriesAsTheyArrive() async throws {
        let archive = try archive()
        let source = GrowingSource(archive)
        let recorder = Recorder()
        let growing = try ZIPAsyncGrowingReader(profile: .storeAndDeflate)
        for length in stride(from: 0, to: archive.count, by: 4093) {
            await source.grow(to: length)
            let stop = try await growing.read(source) { await recorder.make($0) }
            if case .needsMoreBytes(_, let minimum?) = stop { #expect(minimum > UInt64(length)) }
        }
        await source.grow(to: archive.count)
        let stop = try await growing.read(source) { await recorder.make($0) }
        let reader = try ZIPReader(data: archive, profile: .storeAndDeflate)
        let completed = await recorder.completed
        let last = try #require(completed.last)
        #expect(stop == .centralDirectory(at: last.nextOffset))
        #expect(await recorder.finished["export/chat.json"] == text)
        #expect(await recorder.finished["export/media.bin"] == noise.bytes)
        #expect(await recorder.finished["export/stored.bin"] == noise.bytes)
        #expect(await recorder.made == 5)
        #expect(await recorder.aborted.isEmpty)
        #expect(await recorder.largest <= 65_536)
        #expect(completed.map(\.entry.path) == reader.entries.map(\.path))
        #expect(completed.map(\.entry.offset) == reader.entries.map(\.localHeaderOffset))
        #expect(completed.map(\.crc32) == reader.entries.map(\.crc32))
        #expect(completed.map(\.size) == reader.entries.map(\.size))
        #expect(completed.map(\.compressedSize) == reader.entries.map(\.compressedSize))
        #expect(completed.map(\.entry.usesDataDescriptor) == [false, true, true, false, false])
        #expect(completed.map { $0.entry.flags & 8 } == [0, 8, 8, 0, 0])
        // An entry that is cut off continues; it doesn't start over.
        #expect(await source.served < archive.count * 2)
    }

    @Test func agreesWithTheSynchronousReaderOnDamage() async throws {
        let archive = try ZIPWriter.write(
            [
                .file("a.txt", Data(String(repeating: "Hallo ", count: 60).utf8), method: .deflate),
                .file("b.txt", Data(repeating: 7, count: 90)),
            ], options: .storeAndDeflate)
        for index in 0..<archive.count {
            var damaged = archive
            damaged[index] ^= UInt8(truncatingIfNeeded: index &* 37 | 1)
            let source = GrowingSource(damaged)
            await source.grow(to: damaged.count)
            let expected = try ZIPGrowingReader(profile: .storeAndDeflate)
            let growing = try ZIPAsyncGrowingReader(profile: .storeAndDeflate)
            var kinds: [ZIPError.Kind?] = []
            do {
                try expected.read(ZIPDataSource(damaged))
                kinds.append(nil)
            } catch let error as ZIPError { kinds.append(error.kind) }
            do {
                try await growing.read(source)
                kinds.append(nil)
            } catch let error as ZIPError { kinds.append(error.kind) }
            #expect(kinds[0] == kinds[1], "byte \(index)")
            #expect(await growing.checkpoint == expected.checkpoint, "byte \(index)")
        }
    }

    @Test func abortsWhenTheSinkRefusesAnEntry() async throws {
        let archive = try archive()
        let source = GrowingSource(archive)
        await source.grow(to: archive.count)
        let recorder = Recorder()
        await recorder.refuse("export/media.bin")
        let growing = try ZIPAsyncGrowingReader(profile: .storeAndDeflate)
        await #expect(throws: SinkFailure.self) { try await growing.read(source) { await recorder.make($0) } }
        #expect(await recorder.aborted == ["export/media.bin"])
        #expect(await growing.checkpoint.entries == 2)
        // Another reader continues at the entry that failed.
        let resumed = try ZIPAsyncGrowingReader(profile: .storeAndDeflate, checkpoint: await growing.checkpoint)
        try await resumed.read(source)
        #expect(await resumed.checkpoint.entries == 5)
    }

    @Test func abandonsAnOpenEntry() async throws {
        let archive = try archive()
        let source = GrowingSource(archive)
        await source.grow(to: 100_000)
        let recorder = Recorder()
        let growing = try ZIPAsyncGrowingReader(profile: .storeAndDeflate)
        try await growing.read(source) { await recorder.make($0) }
        #expect(await recorder.aborted.isEmpty)
        try await growing.abandon()
        #expect(await recorder.aborted == ["export/media.bin"])
        await source.grow(to: archive.count)
        try await growing.read(source) { await recorder.make($0) }
        #expect(await recorder.finished["export/media.bin"] == noise.bytes)
    }

    @Test func abortsWhenCancelled() async throws {
        let archive = try archive()
        let source = GrowingSource(archive)
        await source.grow(to: archive.count)
        let recorder = Recorder()
        let growing = try ZIPAsyncGrowingReader(profile: .storeAndDeflate)
        let task = Task {
            try await growing.read(source) { entry in
                if entry.path == "export/chat.json" { withUnsafeCurrentTask { $0?.cancel() } }
                return await recorder.make(entry)
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await recorder.aborted == ["export/chat.json"])
    }

    @Test func passesLargeRatiosInBoundedPieces() async throws {
        let zeros = Data(count: 16 << 20)
        let archive = try ZIPWriter.write([.file("null.bin", zeros, method: .deflate)], options: .storeAndDeflate)
        let source = GrowingSource(archive)
        await source.grow(to: archive.count)
        let recorder = Recorder()
        var profile = ZIPReadProfile.storeAndDeflate
        profile.limits.maximumRatio = .max
        try await ZIPAsyncGrowingReader(profile: profile).read(source) { await recorder.make($0) }
        #expect(await recorder.finished["null.bin"] == zeros)
        #expect(await recorder.largest == 65_536)
    }
}
