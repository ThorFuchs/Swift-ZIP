# First version

Swift-ZIP has no tag yet. The proposed first version is **`0.1.0`**. Creating it is a separate step for the
owner; nothing here publishes it.

## What to tag

The merge commit of the pull request that added this file, after its CI passed on `main`. The candidate is
`42114b78ffdb5ac052150d1902b91d7f836b773e`: later commits of that pull request only change
documentation and `Scripts/check-clients.sh`.
Check before tagging that the sources are still the candidate's:

```sh
git diff --stat 42114b78ffdb5ac052150d1902b91d7f836b773e <commit to tag> -- Package.swift Sources   # prints nothing
```

A tag stays where it is. If something is wrong, publish `0.1.1`.

## Compatibility

Against `2a82ad0`, the last revision before the rename, and for users of `453ea39` and `a7cf003`:

- Products `ZIPFormat` and `ZIPDeflate`, their public API, errors, limits and the archive bytes are unchanged.
  `swift package diagnose-api-breaking-changes 2a82ad0` reports no breaking change in either product.
- The internal target `CZlib` is now `CZIPDeflateZlib` and links the same system zlib. It was never a product.
  Code that wrote `import CZlib` without declaring a bridge of its own relied on an implementation detail and
  needs its own bridge.
- SwiftPM refuses a package graph that declares a target name twice, even when nothing uses the target. With the
  new name `ZIPDeflate` works beside packages that declare `CZlib`, such as Swift-Stickers `66deac65`.

Before `1.0.0` a minor version may change the API, a patch version doesn't. Consumers use
`.upToNextMinor(from: "0.1.0")`.

## Supported

| | |
|---|---|
| Tools | Swift 6.0 or later |
| Platforms | macOS 13, iOS 16, tvOS 16, watchOS 9, visionOS 1; Linux |
| `ZIPFormat` | Foundation only |
| `ZIPDeflate` | System zlib: part of Apple's SDKs; `zlib1g-dev` or `zlib-devel` to build on Linux |
| Reading | Stored; Store and Deflate; ZIP64 only with an explicit profile; growing archives |
| Writing | Deterministic Store; Store and Deflate; streaming; ZIP64 only with `.whenNeeded` |

The README lists what is refused.

## Evidence

| Check | Where |
|---|---|
| Unit tests, 104 | Linux with Swift 6.0 and 6.4.2, macOS with Xcode 27.2 |
| Store bytes and order against bytes made without Swift-ZIP | `FormatContractTests`, `StoredProfileTests` |
| ZIP64 at 65 534 and 65 535 entries, and around 4 GiB | `FormatContractTests` |
| Python zipfile and Info-ZIP in both directions | `Scripts/interop.sh` |
| 4.5 GiB entries and a 4.3 GiB archive | `ZIP_INTEROP_LARGE=1 Scripts/interop.sh -c release`, by hand |
| External clients for each product, and beside a `CZlib` | `Scripts/check-clients.sh --show-old-failure` |

`Clients/ZlibCollision/Neighbour` keeps the name `CZlib` on purpose, so the regression doesn't depend on what
other packages call their bridge.

## Order

1. Merge, check `main`, tag Swift-ZIP `0.1.0`.
2. Swift-DocumentKit replaces its revision pin with `.upToNextMinor(from: "0.1.0")`.
3. Swift-DocumentKit repeats its acceptance against the tag.
4. Tag Swift-DocumentKit.
