import CryptoKit
import Foundation
import Security

public enum AuthKeychain: Sendable {
  public static let lanHub = "lan-hub"
  public static let lanPushDeviceToken = "lan-push-device-token"
  public static let cloudSession = "better-auth-session"

  private static func query(_ account: String) -> [String: Any] { [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "app.innei.lody.auth" + BackendEnvironment.storageSuffix,
    kSecAttrAccount as String: account,
  ] }
  public static func read(account: String = cloudSession) throws -> String? {
    var request = query(account)
    request[kSecReturnData as String] = true
    request[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    return token
  }
  public static func save(_ token: String, account: String = cloudSession) throws {
    guard !token.isEmpty else { throw NSError(domain: "LodyKit.Auth", code: 1) }
    StreamsGrantKeychain.clear()
    let values = [kSecValueData as String: Data(token.utf8)]
    var status = SecItemUpdate(query(account) as CFDictionary, values as CFDictionary)
    if status == errSecItemNotFound {
      var item = query(account).merging(values) { _, value in value }
      item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = SecItemAdd(item as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
  }
  public static func clear(account: String = cloudSession) throws {
    StreamsGrantKeychain.clear()
    let status = SecItemDelete(query(account) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
  }
}

/// Caches the latest short-lived workspace Streams grant in Keychain across app launches,
/// bound to `(site, SHA256(authToken), userId, workspaceId)`.
enum StreamsGrantKeychain {
  struct CachedGrant: Equatable, Sendable {
    let token: String
    let gatewayBaseUrl: String
    let expiresIn: Double
    let shardHostSuffix: String?
  }

  private static let minRemainingSeconds: TimeInterval = 60
  private static let maxLifetimeSeconds: TimeInterval = 86_400

  private struct Record: Codable {
    let site: String
    let authDigest: String
    let userId: String
    let workspaceId: String
    let token: String
    let gatewayBaseUrl: String
    let shardHostSuffix: String?
    let expiresAt: TimeInterval
  }

  private static var query: [String: Any] { [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "ai.lody.mobile.streams-grant" + BackendEnvironment.storageSuffix,
    kSecAttrAccount as String: "workspace-grant",
  ] }

  static func read(workspaceId: String, userId: String, authToken: String, now: Date = Date()) -> CachedGrant? {
    guard !workspaceId.isEmpty, !userId.isEmpty, !authToken.isEmpty else { return nil }
    var request = query
    request[kSecReturnData as String] = true
    request[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data,
          let record = try? JSONDecoder().decode(Record.self, from: data)
    else { return nil }
    guard record.site == BackendEnvironment.site,
          record.userId == userId,
          record.workspaceId == workspaceId,
          record.authDigest == digest(authToken),
          !record.token.isEmpty,
          let url = URL(string: record.gatewayBaseUrl),
          url.scheme == "https", url.user == nil, url.password == nil
    else { return nil }
    let remaining = record.expiresAt - now.timeIntervalSince1970
    guard remaining > minRemainingSeconds, remaining <= maxLifetimeSeconds else { return nil }
    return CachedGrant(
      token: record.token,
      gatewayBaseUrl: record.gatewayBaseUrl,
      expiresIn: remaining,
      shardHostSuffix: record.shardHostSuffix
    )
  }

  static func save(_ grant: CachedGrant, workspaceId: String, userId: String, authToken: String, now: Date = Date()) {
    guard !workspaceId.isEmpty, !userId.isEmpty, !authToken.isEmpty,
          !grant.token.isEmpty, grant.expiresIn > minRemainingSeconds
    else { return }
    let clampedLifetime = min(grant.expiresIn, maxLifetimeSeconds)
    let record = Record(
      site: BackendEnvironment.site,
      authDigest: digest(authToken),
      userId: userId,
      workspaceId: workspaceId,
      token: grant.token,
      gatewayBaseUrl: grant.gatewayBaseUrl,
      shardHostSuffix: grant.shardHostSuffix,
      expiresAt: now.timeIntervalSince1970 + clampedLifetime
    )
    guard let data = try? JSONEncoder().encode(record) else { return }
    let values = [kSecValueData as String: data]
    var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
    if status == errSecItemNotFound {
      var item = query.merging(values) { _, value in value }
      item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = SecItemAdd(item as CFDictionary, nil)
    }
    _ = status
  }

  static func clear() {
    _ = SecItemDelete(query as CFDictionary)
  }

  private static func digest(_ token: String) -> String {
    SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}
