# Provenance

All sources below belong to the same owner as this repository.

| Part | Source | How |
|---|---|---|
| `StoredZIPArchive` | Swift-Markdown-Engine `Sources/SwiftMD/StoredZIPArchive.swift` at `c2bf8fa667c3fe3fed59ffc416dc6a8f321ec7d9` (Apache-2.0); MarkDocs `ExportPackageZIP` writes the same bytes | API, name rule and byte layout kept. Rewritten on `ZIPWriter`. `Tests/ZIPFormatTests/ReferenceStoredZIPArchive.swift` is the unchanged original, renamed, and the parity test compares both byte for byte. |
| `ZipArchive` facade, writer layout, zlib calls | Swift-DocStudio `Sources/ProjectArchive/ZipArchive.swift` at `c7ea5cc56b57b75aabba8344de53b9cb233de7e4` (Apache-2.0) | Public API kept, reading and writing moved onto `ZIPReader` and `ZIPWriter`. Its tests and the Info-ZIP and Python fixtures are carried over in `Tests/ZIPDeflateTests`. |
| Reader checks and streaming | The owner's non-public archive scanner, revision `36648f0` | Design only, no files copied: path rules, Info-ZIP Unicode path field, code page 437 default, flag masks, data descriptors with and without signature, local/central reconciliation, path trie for collisions, bounded 64 KiB streaming with cancellation, `pread` source without following links. `ZIPGrowingReader` follows the same design for growing archives (forward scan of local headers, stop at the central directory or where bytes end, resume from a checkpoint); its code is new. ZIP64 reading and writing follow APPNOTE 6.3.10 and are cross-checked against Python's zipfile and Info-ZIP. The streaming writer and `ZlibDeflateStream` are new code. |

Swift-ZIP is licensed under Apache-2.0 (see `LICENSE`).
