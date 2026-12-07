import UIKit

/// Debug scene for Settings › Members: the production page over a scripted offline team.
@MainActor
enum WorkspaceMembersPreview {
  static func make() -> WorkspaceMembersController {
    let fixture = WorkspaceMembersFixture()
    let workspace = AuthWorkspace(id: "members-fixture", name: "Fixture Team", slug: nil, image: nil, contentMode: .plaintext)
    return WorkspaceMembersController(workspaceId: workspace.id, service: WorkspaceMembersService(
      scope: { _ in fixture.left ? nil : ("u-me", workspace) },
      team: { _ in try fixture.read() },
      invite: { _, email, role in try fixture.invite(email, role) },
      cancelInvitation: { id in fixture.team.invitations.removeAll { $0.id == id } },
      updateRole: { _, id, role in fixture.update(id, role) },
      remove: { _, id in fixture.team.members.removeAll { $0.id == id } },
      leave: { _ in fixture.left = true }
    ))
  }
}

@MainActor
private final class WorkspaceMembersFixture {
  private var first = true
  var left = false
  var team = WorkspaceTeam(
    members: [
      WorkspaceTeamMember(id: "m-owner", userId: "u-owner", name: "Grace Hopper", email: "grace@example.com", image: nil, role: "owner"),
      WorkspaceTeamMember(id: "m-me", userId: "u-me", name: "Ada Lovelace", email: "ada@example.com", image: nil, role: "admin"),
      WorkspaceTeamMember(id: "m-linus", userId: "u-linus", name: "Linus Example", email: "linus@example.com", image: nil, role: "member"),
    ],
    invitations: [
      WorkspaceInvitation(id: "inv-1", email: "new.teammate@example.com", role: "member", status: "pending", expiresAt: nil),
      WorkspaceInvitation(id: "inv-old", email: "expired@example.com", role: "member", status: "pending", expiresAt: Date(timeIntervalSince1970: 0)),
    ]
  )

  func read() throws -> WorkspaceTeam {
    if first {
      first = false
      throw CocoaError(.fileReadUnknown)
    }
    return team
  }

  func invite(_ email: String, _ role: WorkspaceTeamRole) throws -> WorkspaceInvitation {
    if email == "limit@example.com" {
      throw AuthFailure(message: "limit", code: "free_workspace_member_limit_reached")
    }
    let invitation = WorkspaceInvitation(id: "inv-\(team.invitations.count + 1)", email: email, role: role.rawValue, status: "pending", expiresAt: nil)
    team.invitations.append(invitation)
    return invitation
  }

  func update(_ id: String, _ role: WorkspaceTeamRole) {
    guard let index = team.members.firstIndex(where: { $0.id == id }) else { return }
    let member = team.members[index]
    team.members[index] = WorkspaceTeamMember(
      id: member.id, userId: member.userId, name: member.name, email: member.email, image: member.image, role: role.rawValue
    )
  }
}
