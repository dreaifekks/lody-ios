import Foundation

enum WorkspaceTeamRole: String, CaseIterable, Sendable {
  case member, admin
}

struct WorkspaceTeamMember: Equatable, Sendable {
  /// The membership id, which role changes and removal address.
  let id: String
  let userId: String
  let name: String
  let email: String
  let image: String?
  /// Better Auth role list (`owner`, `admin`, `member`, comma separated).
  let role: String

  var roles: Set<String> { Set(role.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }) }
  var isOwner: Bool { roles.contains("owner") }
  var isAdmin: Bool { isOwner || roles.contains("admin") }
  /// The role shown on the row; web `organization.role.*`.
  var displayRole: String {
    if isOwner { return "owner" }
    return roles.contains("admin") ? "admin" : "member"
  }
}

struct WorkspaceInvitation: Equatable, Sendable {
  let id: String
  let email: String
  let role: String
  let status: String
  let expiresAt: Date?
}

struct WorkspaceTeam: Equatable, Sendable {
  var members: [WorkspaceTeamMember]
  var invitations: [WorkspaceInvitation]

  /// Web Settings › Members: the signed-in user first, then the server's order.
  func sorted(userId: String) -> [WorkspaceTeamMember] {
    members.filter { $0.userId == userId } + members.filter { $0.userId != userId }
  }

  func pending(now: Date = Date()) -> [WorkspaceInvitation] {
    invitations.filter { $0.status == "pending" && ($0.expiresAt.map { $0 > now } ?? true) }
  }

  func me(_ userId: String) -> WorkspaceTeamMember? { members.first { $0.userId == userId } }

  /// Owners and admins manage everyone except owners and themselves; plaintext workspaces only, as on web.
  func canManage(_ member: WorkspaceTeamMember, userId: String, encrypted: Bool) -> Bool {
    !encrypted && me(userId)?.isAdmin == true && !member.isOwner && member.userId != userId
  }

  func canInvite(userId: String, encrypted: Bool) -> Bool { !encrypted && me(userId)?.isAdmin == true }

  /// The only owner cannot leave (Better Auth refuses), and encrypted removal belongs to the desktop console.
  func canLeave(userId: String, encrypted: Bool) -> Bool {
    guard !encrypted, let me = me(userId) else { return false }
    return !me.isOwner
  }
}
