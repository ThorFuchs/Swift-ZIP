# Swift-ZIP

Generic ZIP container technology for the document packages: reading, checking
and writing ZIP archives with explicit profiles. Project rules, file system
access and the contents of EPUB, DOCX or ODT stay with their owners.

| Product | Needs | Use |
|---|---|---|
| `ZIPFormat` | Foundation only | Deterministic Store writer, the general and the streaming writer, and the checked reader for stored entries. |
| `ZIPDeflate` | `ZIPFormat`, system zlib | Deflate through zlib for reading and writing, and the `ZipArchive` facade that Swift-DocStudio's `ProjectArchive` offered. |

## Profiles

**Deterministic Store** (`ZIPFormat`, no zlib). `StoredZIPArchive.encode` writes the
same bytes and throws the same failures as the `StoredZIPArchive` of
Swift-Markdown-Engine and MarkDocs' `ExportPackageZIP`: entries in the given order,
stored, 1 January 1980, UTF-8 names, no extra fields, no host attributes. The name
and size profile can be passed explicitly. `ZIPWriter.write(_:options: .deterministic)`
is the general form.

```swift
import ZIPFormat

let epub = try ZIPWriter.write([
    .file("mimetype", Data("application/epub+zip".utf8)),
    .file("OEBPS/content.opf", opf),
])
let reader = try ZIPReader(data: epub)          // .stored profile
let opfBytes = try reader.data(for: reader.entries[1])
```

**Store and Deflate** (`ZIPDeflate`). `ZIPReadProfile.storeAndDeflate` and
`ZIPWriter.Options.storeAndDeflate` add zlib's raw Deflate. Deflate output depends on
the zlib version, so only stored entries are byte-reproducible everywhere.

```swift
import ZIPDeflate

let reader = try ZIPReader(ZIPFileSource(url: archiveURL), profile: .storeAndDeflate)
for entry in reader.entries where entry.kind == .file {
    var sink = MySink(entry.path)                // receives ≤ 64 KiB pieces
    try reader.extract(entry, to: &sink)
}
```

**ZipArchive facade** (`ZIPDeflate`). `ZipArchive.read`, `write`, `normalize`, `Entry`,
`Limits` and `Error` keep the public API of Swift-DocStudio's `ProjectArchive` module,
so `ProjectArchive` and `DocumentImport` can move to Swift-DocumentKit on top of it.

**ZIP64** (`ZIPFormat`). `ZIPReadProfile(zip64: true)` reads ZIP64 end records and
locators, ZIP64 extra fields in central and local headers and 8-byte data
descriptors, for archives and entries of 4 GiB and more and more than 65 535 entries.
`ZIPLimits.zip64Archives` goes with it. Every ZIP64 value is checked against the
classic fields it replaces.

```swift
let profile = ZIPReadProfile(limits: .zip64Archives, zip64: true).withDeflate()
let reader = try ZIPReader(ZIPFileSource(url: exportURL), profile: profile)
```

Writers add ZIP64 only with `ZIPWriter.Options.zip64 = .whenNeeded`, and then only
where a value needs it: entries of 4 GiB and more, entries that start past 4 GiB,
and 65 535 entries or more. Smaller archives keep exactly the bytes of the default
`.never`, which refuses anything larger.

**Streaming writer** (`ZIPFormat`). `ZIPStreamWriter` writes entry by entry to a
`ZIPOutput` (`ZIPFileOutput` for an open `FileHandle`, `ZIPDataOutput` in memory),
so neither entries nor archive have to fit in memory. `add(_:)` writes the same bytes
as `ZIPWriter.write`. `addFile(_:from:method:)` reads a `ZIPByteSource` in 64 KiB
pieces and puts CRC and sizes in a data descriptor after the data; Deflate needs a
compressor that streams, such as `ZlibDeflater`. Names are checked against all
earlier entries; after an error the writer refuses further calls. Opening,
protecting and placing the file stays with the caller.

```swift
var options = ZIPWriter.Options.storeAndDeflate
options.zip64 = .whenNeeded
options.maximumBytes = .max
let writer = ZIPStreamWriter(to: ZIPFileOutput(handle), options: options)
try writer.add(.file("mimetype", Data("application/epub+zip".utf8)))   // sizes in the local header
try writer.addFile("media/film.mp4", from: ZIPFileSource(url: film))
try writer.finish()
```

## What the reader checks

Opening a `ZIPReader` reads the end record, every central directory record and every
local header before any content, and refuses the archive with a `ZIPError` whose
`kind` tells damage from an unsupported feature or a limit:

| Check | Kind |
|---|---|
| End record found exactly at the end, directory bounds, record count and size agree | `corrupt` |
| ZIP64 outside a ZIP64 profile (locator, sentinels, extra field), encryption (flags, AES, strong encryption), multi-part and spanned archives, methods other than Store and Deflate, unknown flags or versions in either header, devices, pipes and sockets | `unsupported` |
| Local header agrees with the directory: name, method, descriptor flag, CRC-32 and sizes; data descriptors with or without signature | `corrupt` |
| Entries that overlap or share bytes, the technique of non-recursive zip bombs | `corrupt` |
| Absolute paths, drive letters, `..`, control characters; with `.portable` also `\`, `:`, empty and `.` components | `unsafePath` |
| Same path twice, a file where a folder is, and by default paths that differ only in case or Unicode normalization | `collision` |
| Entry count, bytes per entry, bytes in total, unpacked-to-packed ratio, path length and depth, all before unpacking | `limitExceeded` |
| While unpacking: never more bytes than declared, Deflate ends exactly at the stored size, CRC-32 | `corrupt`, `checksumMismatch` |

Unpacking streams through a `ZIPEntrySink` in pieces of at most 64 KiB and calls its
`abort()` on any failure or cancellation (`CancellationError`), so a caller never
publishes a half-written file. `ZIPFileSource` reads with `pread`, so archives far
larger than memory are unpacked entry by entry. Placing files on disk, link and
overwrite protection and atomic publication belong to Swift-DocumentKit.

Names are UTF-8 when flagged, else the Info-ZIP Unicode path field when its CRC
matches, else UTF-8 when valid (macOS and Info-ZIP omit the flag), else code page 437.
`profile.legacyNames = .codePage437` skips the UTF-8 guess, for callers that already
stored names decoded that way. `profile.collisions = .unchecked` leaves collisions to
the caller, for example when it creates each file only if it doesn't exist.

**Growing archives** (`ZIPFormat`). `ZIPGrowingReader` reads an archive that is still
being downloaded or written, front to back through its local headers. Each `read(_:into:)`
delivers the entries that are complete so far and stops with `.needsMoreBytes(at:)` or,
once all entries are read, `.centralDirectory(at:)`. The same profile applies: paths,
collisions, limits, methods, ZIP64, sizes and CRC-32; for Deflate entries with a data
descriptor the ratio and size limits are checked while unpacking. A `Codable` checkpoint
(offset, counts, paths) lets another process continue. An entry that is cut off stays
open with its sink and continues on the next call, so a large entry is unpacked once;
`abandon()` aborts it. Stored entries with a data descriptor have no
recognizable end unless the local header names their size. Without it they are refused,
including those of `ZIPStreamWriter.addFile` with `.stored`; use `.deflate` there for
archives that are read while they grow. When the archive is complete, check it with
`ZIPReader`, which also sees the central directory.

```swift
let growing = try ZIPGrowingReader(profile: .storeAndDeflate)
let stop = try growing.read(ZIPFileSource(url: partialURL)) { entry in MySink(entry.path) }
saveCheckpoint(growing.checkpoint)
```

`ZIPAsyncGrowingReader` does the same with a `ZIPAsyncByteSource` and
`ZIPAsyncEntrySink`s, such as actors. It waits for each sink call before it unpacks
more, and holds at most 64 KiB of input and about 1 MiB of output. `finish(_:)` gets a
`ZIPCompletedEntry` with the checked CRC-32, sizes and the offset after the entry, and
the next entry starts only when it returned. A stop with `.needsMoreBytes` names the
archive size from which another read can get further, when the headers tell.

```swift
let growing = try ZIPAsyncGrowingReader(profile: .storeAndDeflate)
let stop = try await growing.read(download) { entry in await store.sink(for: entry) }
```

Symbolic links are reported as `.symbolicLink`; the facade skips them.

## Not supported

Encryption, multi-part archives, compression methods other than Store
and Deflate, stored entries of unknown size in growing archives, and self-extracting archives
with a prefix. The default profiles also refuse ZIP64.

## Changes against Swift-DocStudio's ZipArchive

- Entries that collide, also by case or Unicode form, are refused as `unsafePath`.
  Before, both were returned and the last one won on disk.
- Names with control characters are refused; legacy names decode as code page 437
  instead of Latin-1.
- Overlapping entries, local headers that contradict the directory, wrong data
  descriptors and Deflate data after the stream end are refused.
- `normalize(_:)` is public, for `ProjectArchive`.

## Checks

```sh
swift test                       # Linux and macOS
Scripts/check-clients.sh         # external packages for each product, and ZIPDeflate beside a `CZlib` target
Scripts/interop.sh               # Python zipfile and Info-ZIP in both directions, ZIP64 included
ZIP_INTEROP_LARGE=1 Scripts/interop.sh -c release   # adds 4.5 GiB entries and a 4.3 GiB written archive
swift format lint --strict --recursive Sources Tests Clients Package.swift
```

The zlib bridge is an internal target named `CZIPDeflateZlib`, because SwiftPM wants target names to be unique
across a whole package graph. [Docs/Release.md](Docs/Release.md) proposes the first version and lists what it
supports.

See [Docs/Provenance.md](Docs/Provenance.md) for the sources this package was built from.
