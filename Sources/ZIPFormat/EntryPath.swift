import Foundation

/// How a reader treats entry names.
public enum ZIPPathRule: Sendable, Hashable {
    /// Names must already be canonical relative paths: `/` between
    /// non-empty components, no `.` or `..`, no `\`, `:` or control
    /// characters, no leading `/`.
    case portable
    /// Names are cleaned up first, as archives from Windows tools need: `\`
    /// becomes `/`, empty and `.` components are dropped. Absolute paths,
    /// drive letters, `..` and control characters are still refused.
    case normalizing
}

/// Which names count as the same path when looking for collisions.
public enum ZIPCollisionRule: Sendable, Hashable {
    /// Only identical paths collide.
    case exact
    /// Paths that differ only in letter case or Unicode normalization collide,
    /// as they would on the default macOS and Windows file systems.
    case foldingCaseAndUnicode
    /// Nothing collides here: the caller finds collisions itself, for example
    /// when it creates each file only if it doesn't exist. Growing readers
    /// then keep no paths, so their checkpoints stay small.
    case unchecked
}

/// How names are decoded that are neither flagged as UTF-8 nor have a valid
/// Info-ZIP Unicode path field.
public enum ZIPLegacyNameRule: Sendable, Hashable {
    /// UTF-8 when the bytes are valid UTF-8, because macOS and Info-ZIP omit
    /// the flag, else code page 437.
    case detectUTF8
    /// Always code page 437, as the ZIP specification says.
    case codePage437
}

enum EntryPath {
    /// Decodes an entry name: UTF-8 when flagged, else the Info-ZIP Unicode
    /// path field when its CRC matches, else UTF-8 when the bytes are valid
    /// (macOS and Info-ZIP omit the flag), else IBM code page 437.
    static func decode(_ raw: Data, utf8Flag: Bool, unicodePath: String?, legacy: ZIPLegacyNameRule, at offset: UInt64)
        throws -> String
    {
        if utf8Flag {
            guard let name = String(data: raw, encoding: .utf8) else {
                throw ZIPError.corrupt("entry name is flagged UTF-8 but is not", at: offset)
            }
            return name
        }
        if let unicodePath { return unicodePath }
        if legacy == .detectUTF8, let name = String(data: raw, encoding: .utf8) { return name }
        var scalars = String.UnicodeScalarView()
        for byte in raw {
            scalars.append(byte < 0x80 ? Unicode.Scalar(byte) : cp437High[Int(byte - 0x80)])
        }
        return String(scalars)
    }

    /// The components of `name`, or an empty array for the archive root.
    static func components(of name: String, rule: ZIPPathRule) throws -> [Substring] {
        let unsafe = ZIPError(.unsafePath, "unsafe entry name", path: name)
        guard !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { throw unsafe }
        var body = Substring(name)
        if body.hasSuffix("/") || (rule == .normalizing && body.hasSuffix("\\")) { body = body.dropLast() }
        switch rule {
        case .portable:
            let parts = body.split(separator: "/", omittingEmptySubsequences: false)
            guard !body.isEmpty, !body.contains("\\"), !body.contains(":"),
                parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
            else { throw unsafe }
            return parts
        case .normalizing:
            let unified = body.replacingOccurrences(of: "\\", with: "/")
            let drive = unified.count >= 2 && unified.first!.isLetter && unified.dropFirst().first == ":"
            guard !unified.hasPrefix("/"), !drive else { throw unsafe }
            var parts: [Substring] = []
            for part in Substring(unified).split(separator: "/", omittingEmptySubsequences: true) where part != "." {
                guard part != ".." else { throw unsafe }
                parts.append(part)
            }
            return parts
        }
    }

    static func key(_ component: Substring, rule: ZIPCollisionRule) -> String {
        switch rule {
        case .exact, .unchecked: String(component)
        case .foldingCaseAndUnicode: String(component).precomposedStringWithCanonicalMapping.lowercased()
        }
    }

    private static let cp437High: [Unicode.Scalar] = Array(
        "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{00A0}"
            .unicodeScalars)
}

/// Finds entries that would land on the same path, or a file where a folder
/// is, in time linear in the number of path components.
struct PathIndex {
    private struct Node {
        var children: [String: Int] = [:]
        var isFile = false
        var isDirectory = false
    }

    private var nodes = [Node()]
    let rule: ZIPCollisionRule

    init(rule: ZIPCollisionRule) { self.rule = rule }

    /// Records a path; throws ``ZIPError/Kind/collision`` when it clashes.
    mutating func insert(_ components: [Substring], isDirectory: Bool, name: String) throws {
        guard rule != .unchecked else { return }
        let collision = ZIPError(.collision, "entry collides with another entry", path: name)
        var current = 0
        for component in components {
            if nodes[current].isFile { throw collision }
            let key = EntryPath.key(component, rule: rule)
            if let child = nodes[current].children[key] {
                current = child
            } else {
                nodes.append(Node())
                nodes[current].children[key] = nodes.count - 1
                current = nodes.count - 1
            }
        }
        if isDirectory {
            if nodes[current].isFile { throw collision }
            nodes[current].isDirectory = true
        } else {
            if nodes[current].isFile || nodes[current].isDirectory || !nodes[current].children.isEmpty {
                throw collision
            }
            nodes[current].isFile = true
        }
    }
}

extension ZIPPathRule {
    /// The checked components of an entry name under this rule, or an empty
    /// array for the archive root.
    ///
    /// - Throws: ``ZIPError`` of kind ``ZIPError/Kind/unsafePath``.
    public func components(of name: String) throws -> [String] {
        try EntryPath.components(of: name, rule: self).map(String.init)
    }
}
