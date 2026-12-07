import Darwin
import Foundation

/// Validation and autolink normalization for `http://` and `https://` URLs in Markdown.
enum ChatWebLink {
  struct SplitAutolink: Equatable {
    let destination: String
    let label: String
    let trailing: String
  }

  private static let disallowedInlineCodeScalars: Set<Unicode.Scalar> = [
    "{", "}", "<", ">", "\"", "`", "\\", "^", "|",
  ]
  private static let trailingASCIIPunctuation: Set<Character> = [
    "]", "}", ")", "\"", "'", ".", ",", ":", ";", "!", "?",
  ]
  private static let uriUnescapedASCII: Set<UInt8> = Set(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789;,/?:@&=+$-_.!~*'()#".utf8
  )
  private static let hexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)

  static func hasExplicitHTTPScheme(_ value: String) -> Bool {
    let prefix = value.prefix(8).lowercased()
    return prefix.hasPrefix("http://") || prefix.hasPrefix("https://")
  }

  /// Percent-encode only non-ASCII UTF-8 bytes so iOS 16.4 `URLComponents`/`URL`
  /// accept Unicode paths without double-encoding existing `%XX` sequences.
  static func encodeNonASCIIBytes(_ value: String) -> String {
    var result: [UInt8] = []
    result.reserveCapacity(value.utf8.count)
    for byte in value.utf8 {
      if byte < 0x80 {
        result.append(byte)
      } else {
        result.append(UInt8(ascii: "%"))
        result.append(hexDigits[Int(byte >> 4)])
        result.append(hexDigits[Int(byte & 0x0F)])
      }
    }
    return String(decoding: result, as: UTF8.self)
  }

  /// ECMA-262 `encodeURI` equivalent used to match percent-encoded autolink destinations.
  static func encodeURI(_ value: String) -> String {
    var result: [UInt8] = []
    result.reserveCapacity(value.utf8.count)
    for byte in value.utf8 {
      if uriUnescapedASCII.contains(byte) {
        result.append(byte)
      } else {
        result.append(UInt8(ascii: "%"))
        result.append(hexDigits[Int(byte >> 4)])
        result.append(hexDigits[Int(byte & 0x0F)])
      }
    }
    return String(decoding: result, as: UTF8.self)
  }

  /// Parse an explicit `http://` or `https://` URL that can be opened externally,
  /// preserving iOS 16.4 compatibility for non-ASCII paths.
  static func openableURL(_ href: String) -> URL? {
    let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, hasExplicitHTTPScheme(trimmed) else { return nil }
    let asciiSafe = encodeNonASCIIBytes(trimmed)
    guard var components = URLComponents(string: asciiSafe),
          let scheme = components.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          let host = components.host, !host.isEmpty,
          hasValidPort(components) else {
      return nil
    }
    components.scheme = scheme
    return components.url
  }

  /// Match inline code whose entire trimmed span is a valid non-loopback `http(s)` URL.
  /// Rejects `www.` shorthand, internal whitespace, control characters, and template syntax.
  static func inlineCodeURL(_ code: String) -> String? {
    let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          hasExplicitHTTPScheme(trimmed),
          !containsDisallowedInlineCodeScalar(trimmed),
          let host = validatedHost(from: trimmed),
          !isLoopbackHost(host) else {
      return nil
    }
    return trimmed
  }

  /// True for loopback and unspecified local-only hosts: `localhost`, `*.localhost`
  /// (with optional trailing dot), `127.0.0.0/8` (including shorthand/octal/hex/integer
  /// IPv4 forms), `0.0.0.0`, `::1`, `::`, IPv4-mapped and IPv4-compatible loopback/unspecified
  /// IPv6 addresses, and malformed IPv6 literals (fail-closed).
  static func isLoopbackHost(_ rawHost: String) -> Bool {
    var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !host.isEmpty else { return false }
    let isBracketedIPv6 = host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2
    if isBracketedIPv6 {
      host = String(host.dropFirst().dropLast())
    }
    if isBracketedIPv6 || host.contains(":") {
      if let zone = host.firstIndex(of: "%") {
        host = String(host[..<zone])
      }
      var addr6 = in6_addr()
      guard inet_pton(AF_INET6, host, &addr6) == 1 else { return true }
      let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
      guard bytes[0..<10].allSatisfy({ $0 == 0 }) else { return false }
      if bytes[10] == 0 && bytes[11] == 0 {
        let isZeroOrLoopback = bytes[12] == 0 && bytes[13] == 0 && bytes[14] == 0 && (bytes[15] == 0 || bytes[15] == 1)
        return isZeroOrLoopback || bytes[12] == 127
      }
      if bytes[10] == 0xFF && bytes[11] == 0xFF {
        let isZero = bytes[12] == 0 && bytes[13] == 0 && bytes[14] == 0 && bytes[15] == 0
        return bytes[12] == 127 || isZero
      }
      return false
    }

    if let decoded = host.removingPercentEncoding, !decoded.isEmpty {
      host = decoded
    }
    var domain = host.lowercased()
    while domain.hasSuffix(".") { domain.removeLast() }
    if domain == "localhost" || domain.hasSuffix(".localhost") {
      return true
    }

    if let ipv4 = parseIPv4Host(domain) {
      return ipv4.0 == 127 || (ipv4.0 == 0 && ipv4.1 == 0 && ipv4.2 == 0 && ipv4.3 == 0)
    }

    return false
  }

  private static func parseIPv4Part(_ part: Substring) -> UInt64? {
    guard !part.isEmpty else { return nil }
    if part.hasPrefix("0x") || part.hasPrefix("0X") {
      let hex = part.dropFirst(2)
      if hex.isEmpty { return 0 }
      guard hex.allSatisfy({ $0.isHexDigit }) else { return nil }
      return UInt64(hex, radix: 16)
    }
    if part.count > 1 && part.hasPrefix("0") {
      guard part.allSatisfy({ $0 >= "0" && $0 <= "7" }) else { return nil }
      return UInt64(part, radix: 8)
    }
    guard part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
    return UInt64(part, radix: 10)
  }

  private static func parseIPv4Host(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard !parts.isEmpty, parts.count <= 4 else { return nil }
    var values: [UInt64] = []
    values.reserveCapacity(parts.count)
    for part in parts {
      guard let parsed = parseIPv4Part(part) else { return nil }
      values.append(parsed)
    }
    switch values.count {
    case 1:
      let value = values[0]
      guard value <= 0xFFFF_FFFF else { return nil }
      return (UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF))
    case 2:
      guard values[0] <= 0xFF, values[1] <= 0xFF_FFFF else { return nil }
      return (UInt8(values[0]), UInt8((values[1] >> 16) & 0xFF), UInt8((values[1] >> 8) & 0xFF), UInt8(values[1] & 0xFF))
    case 3:
      guard values[0] <= 0xFF, values[1] <= 0xFF, values[2] <= 0xFFFF else { return nil }
      return (UInt8(values[0]), UInt8(values[1]), UInt8((values[2] >> 8) & 0xFF), UInt8(values[2] & 0xFF))
    default:
      guard values.allSatisfy({ $0 <= 0xFF }) else { return nil }
      return (UInt8(values[0]), UInt8(values[1]), UInt8(values[2]), UInt8(values[3]))
    }
  }

  static func isLoopbackURL(_ rawURL: String) -> Bool {
    let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard hasExplicitHTTPScheme(trimmed) else { return false }
    let asciiSafe = encodeNonASCIIBytes(trimmed)
    if let components = URLComponents(string: asciiSafe),
       let host = components.host, !host.isEmpty,
       isLoopbackHost(host) {
      return true
    }
    guard let host = extractAuthorityHost(from: trimmed) else { return false }
    return isLoopbackHost(host)
  }

  /// Distinguish bare GFM autolinks from authored `[label](url)` links using single-text
  /// label parity against raw or percent-encoded destinations.
  static func isBareAutolink(destination: String, label: String) -> Bool {
    guard !destination.isEmpty, !label.isEmpty else { return false }
    if hasExplicitHTTPScheme(label) {
      return matchesDestination(destination, raw: label)
    }
    if label.prefix(4).lowercased() == "www.", destination.prefix(7).lowercased() == "http://" {
      return matchesDestination(String(destination.dropFirst(7)), raw: label)
    }
    return false
  }

  /// Truncate a bare GFM autolink at the first non-ASCII punctuation or separator and
  /// any unbalanced trailing ASCII punctuation, keeping destination and label aligned.
  static func splitBareAutolink(destination: String, label: String) -> SplitAutolink? {
    guard let boundary = firstNonASCIIBoundaryIndex(in: label), boundary > label.startIndex else {
      return nil
    }
    var url = String(label[..<boundary])
    var trailing = String(label[boundary...])

    while let last = url.last {
      if last == ")" && count(")", in: url) <= count("(", in: url) { break }
      if last == "]" && count("]", in: url) <= count("[", in: url) { break }
      if last == "}" && count("}", in: url) <= count("{", in: url) { break }
      guard trailingASCIIPunctuation.contains(last) else { break }
      trailing.insert(last, at: trailing.startIndex)
      url.removeLast()
    }

    guard !url.isEmpty, !trailing.isEmpty,
          hasValidAutolinkHostPrefix(url),
          let truncatedDestination = truncateAutolinkDestination(destination, tail: trailing),
          !truncatedDestination.isEmpty else {
      return nil
    }
    return SplitAutolink(destination: truncatedDestination, label: url, trailing: trailing)
  }

  /// Trim `tail` from `destination` only when it matches raw or percent-encoded form.
  static func truncateAutolinkDestination(_ destination: String, tail: String) -> String? {
    if destination.hasSuffix(tail) {
      return String(destination.dropLast(tail.count))
    }
    let encodedURI = encodeURI(tail)
    if encodedURI != tail, destination.hasSuffix(encodedURI) {
      return String(destination.dropLast(encodedURI.count))
    }
    let encodedNonASCII = encodeNonASCIIBytes(tail)
    if encodedNonASCII != tail, destination.hasSuffix(encodedNonASCII) {
      return String(destination.dropLast(encodedNonASCII.count))
    }
    return nil
  }

  private static func matchesDestination(_ destination: String, raw: String) -> Bool {
    if destination == raw { return true }
    let encodedURI = encodeURI(raw)
    if encodedURI != raw, destination == encodedURI { return true }
    let encodedNonASCII = encodeNonASCIIBytes(raw)
    return encodedNonASCII != raw && destination == encodedNonASCII
  }

  private static func containsDisallowedInlineCodeScalar(_ value: String) -> Bool {
    for scalar in value.unicodeScalars {
      if scalar.properties.isWhitespace { return true }
      if scalar.value < 0x20 || scalar.value == 0x7F || scalar.properties.generalCategory == .control {
        return true
      }
      if disallowedInlineCodeScalars.contains(scalar) { return true }
    }
    return false
  }

  private static func hasValidPort(_ components: URLComponents) -> Bool {
    if components.rangeOfPort != nil {
      guard let port = components.port, (1...65535).contains(port) else { return false }
    }
    return true
  }

  private static func validatedHost(from raw: String) -> String? {
    let asciiSafe = encodeNonASCIIBytes(raw)
    guard let components = URLComponents(string: asciiSafe),
          let scheme = components.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          components.url != nil,
          let host = components.host, !host.isEmpty,
          hasValidPort(components) else {
      return nil
    }
    if host.contains(":") {
      var candidate = host
      if candidate.hasPrefix("["), candidate.hasSuffix("]"), candidate.count >= 2 {
        candidate = String(candidate.dropFirst().dropLast())
      }
      if let zone = candidate.firstIndex(of: "%") {
        candidate = String(candidate[..<zone])
      }
      var addr6 = in6_addr()
      guard inet_pton(AF_INET6, candidate, &addr6) == 1 else { return nil }
      return host
    }
    if host.hasPrefix(".") || host.contains("..") { return nil }
    var normalized = host
    if normalized.hasSuffix(".") { normalized.removeLast() }
    guard !normalized.isEmpty else { return nil }
    return host
  }

  private static func extractAuthorityHost(from value: String) -> String? {
    guard let schemeEnd = value.range(of: "://") else { return nil }
    let rest = value[schemeEnd.upperBound...]
    let authorityEnd = rest.firstIndex(where: { $0 == "/" || $0 == "\\" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
    var authority = rest[..<authorityEnd]
    if let at = authority.lastIndex(of: "@") {
      authority = authority[authority.index(after: at)...]
    }
    guard !authority.isEmpty else { return nil }
    if authority.hasPrefix("[") {
      guard let close = authority.firstIndex(of: "]") else { return nil }
      return String(authority[...close])
    }
    if let colon = authority.firstIndex(of: ":") {
      return String(authority[..<colon])
    }
    return String(authority)
  }

  private static func hasValidAutolinkHostPrefix(_ value: String) -> Bool {
    if let schemeEnd = value.range(of: "://") {
      let rest = value[schemeEnd.upperBound...]
      guard let first = rest.first else { return false }
      return first != "/" && first != "?" && first != "#" && first != ":"
    }
    if value.prefix(4).lowercased() == "www." {
      let rest = value.dropFirst(4)
      guard let first = rest.first else { return false }
      return first != "/" && first != "?" && first != "#" && first != ":"
    }
    return false
  }

  private static func firstNonASCIIBoundaryIndex(in value: String) -> String.Index? {
    var index = value.startIndex
    while index < value.endIndex {
      let next = value.index(after: index)
      if value[index].unicodeScalars.contains(where: isNonASCIIURLBoundary) {
        return index
      }
      index = next
    }
    return nil
  }

  private static func isNonASCIIURLBoundary(_ scalar: Unicode.Scalar) -> Bool {
    guard !scalar.isASCII else { return false }
    switch scalar.properties.generalCategory {
    case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
         .initialPunctuation, .finalPunctuation, .otherPunctuation,
         .spaceSeparator, .lineSeparator, .paragraphSeparator:
      return true
    default:
      return false
    }
  }

  private static func count(_ target: Character, in value: String) -> Int {
    var total = 0
    for character in value where character == target {
      total += 1
    }
    return total
  }
}
