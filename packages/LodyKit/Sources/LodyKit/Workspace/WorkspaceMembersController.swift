import UIKit

/// Web Settings › Members (non-encrypted workspaces): members with their roles, pending invitations, invite,
/// role changes, removal and Leave. Every write goes to Better Auth, which authorizes it; the page re-reads after each.
@MainActor
struct WorkspaceMembersService {
  /// The signed-in user and the workspace while it is still in the account; nil once it is gone.
  var scope: @MainActor (String) -> (userId: String, workspace: AuthWorkspace)?
  var team: @MainActor (String) async throws -> WorkspaceTeam
  var invite: @MainActor (String, String, WorkspaceTeamRole) async throws -> WorkspaceInvitation
  var cancelInvitation: @MainActor (String) async throws -> Void
  var updateRole: @MainActor (String, String, WorkspaceTeamRole) async throws -> Void
  var remove: @MainActor (String, String) async throws -> Void
  var leave: @MainActor (String) async throws -> Void

  static var live: WorkspaceMembersService {
    let session = AuthSession.shared
    return WorkspaceMembersService(
      scope: { id in
        guard let account = session.snapshot.account, let workspace = account.workspaces.first(where: { $0.id == id }) else { return nil }
        return (account.user.id, workspace)
      },
      team: { id in try await session.team { try await $0.team(token: $1, workspaceId: id) } },
      invite: { id, email, role in try await session.team { try await $0.invite(token: $1, workspaceId: id, email: email, role: role) } },
      cancelInvitation: { id in try await session.team { try await $0.cancelInvitation(token: $1, invitationId: id) } },
      updateRole: { id, member, role in try await session.team { try await $0.updateRole(token: $1, workspaceId: id, memberId: member, role: role) } },
      remove: { id, member in try await session.team { try await $0.removeMember(token: $1, workspaceId: id, memberId: member) } },
      leave: { id in try await session.leaveWorkspace(id: id) }
    )
  }
}

enum WorkspaceMembersSections {
  static func make(_ team: WorkspaceTeam, userId: String, encrypted: Bool, busy: Bool) -> [LodyListSection] {
    var members = LodyListSection()
    members.id = "members"
    members.header = text("title")
    members.footer = encrypted ? text("encrypted") : ""
    members.rows = team.sorted(userId: userId).map { member in
      var row = LodyListRow()
      row.id = "member:\(member.id)"
      let name = member.name.isEmpty ? member.email : member.name
      row.title = member.userId == userId ? "\(name) (\(text("you")))" : name
      row.subtitle = member.name.isEmpty ? "" : member.email
      row.value = text("role.\(member.displayRole)")
      row.accessibilityValue = row.value
      row.image = member.image ?? ""
      if row.image.isEmpty { row.monogram = String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased() }
      if !busy, team.canManage(member, userId: userId, encrypted: encrypted) {
        row.action = true
        row.menuActions = WorkspaceTeamRole.allCases.map { role in
          var action = LodyListAction()
          action.id = "role:\(role.rawValue)"
          action.title = text("role.\(role.rawValue)")
          action.symbol = member.displayRole == role.rawValue ? "checkmark" : ""
          return action
        } + [destructive("remove", text("remove"), symbol: "person.badge.minus")]
      }
      return row
    }
    var sections = [members]
    let pending = team.pending()
    if !pending.isEmpty, !encrypted {
      var invitations = LodyListSection()
      invitations.id = "invitations"
      invitations.header = text("invitations")
      let manage = team.canInvite(userId: userId, encrypted: encrypted)
      invitations.rows = pending.map { invitation in
        var row = LodyListRow()
        row.id = "invitation:\(invitation.id)"
        row.title = invitation.email
        row.subtitle = text("role.\(invitation.role == "admin" ? "admin" : "member")")
        row.image = "envelope"
        row.action = !busy
        var copy = LodyListAction()
        copy.id = "copy"
        copy.title = text("copyLink")
        copy.symbol = "link"
        row.menuActions = [copy]
        if manage { row.menuActions.append(destructive("withdraw", text("withdraw"), symbol: "xmark")) }
        return row
      }
      sections.append(invitations)
    }
    guard !encrypted, let me = team.me(userId) else { return sections }
    var leave = LodyListSection()
    leave.id = "leave"
    var row = LodyListRow()
    row.id = "leave"
    row.title = text("leave")
    row.destructive = true
    row.action = !busy && !me.isOwner
    leave.rows = [row]
    leave.footer = text(me.isOwner ? "ownerHint" : "leaveHint")
    sections.append(leave)
    return sections
  }

  private static func destructive(_ id: String, _ title: String, symbol: String) -> LodyListAction {
    var action = LodyListAction()
    action.id = id
    action.title = title
    action.symbol = symbol
    action.destructive = true
    return action
  }

  static func text(_ key: String) -> String {
    String(localized: String.LocalizationValue("workspace.members." + key), bundle: .lody)
  }
}

@MainActor
final class WorkspaceMembersController: UIViewController {
  private let list = LodyGroupedList(frame: .zero)
  private let workspaceId: String
  private let service: WorkspaceMembersService
  private var team: WorkspaceTeam?
  private var loading = true
  private var failed = false
  private var pulled = false
  private var busy = false
  private var version = 0
  private var observer: NSObjectProtocol?

  init(workspaceId: String, service: WorkspaceMembersService = .live) {
    self.workspaceId = workspaceId
    self.service = service
    super.init(nibName: nil, bundle: nil)
    title = WorkspaceMembersSections.text("title")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

  private var userId: String { service.scope(workspaceId)?.userId ?? "" }
  private var workspace: AuthWorkspace? { service.scope(workspaceId)?.workspace }
  private var encrypted: Bool { workspace?.resolvedMode == .e2ee }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    list.setRefreshEnabled(true)
    view.addSubview(list)
    observer = NotificationCenter.default.addObserver(forName: .lodyAuthDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.authChanged() }
    }
    refresh()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    renderHeader()
  }

  private func authChanged() {
    guard workspace == nil else { return render() }
    close()
  }

  private func refresh() {
    version += 1
    let id = version
    loading = true
    render()
    Task { [weak self, service, workspaceId] in
      let next = try? await service.team(workspaceId)
      guard let self, self.version == id else { return }
      if let next { self.team = next }
      self.failed = next == nil
      self.loading = false
      self.pulled = false
      self.render()
    }
  }

  private func render() {
    let state = LodyListState.make(title: WorkspaceMembersSections.text("unavailable"), hasData: team != nil, loading: loading, failed: failed)
    list.setRefreshing(pulled && loading)
    list.setLoading(state.loading)
    list.setNotice(state.notice)
    list.setUnavailable(state.unavailable)
    list.setSections(team.map { WorkspaceMembersSections.make($0, userId: userId, encrypted: encrypted, busy: busy) } ?? [])
    renderHeader()
  }

  private func renderHeader() {
    let invite = LodyFormController.barButton(symbol: "person.badge.plus", label: WorkspaceMembersSections.text("invite")) { [weak self] in
      self?.invite()
    }
    invite.isEnabled = !busy && team?.canInvite(userId: userId, encrypted: encrypted) == true
    parent?.navigationItem.rightBarButtonItems = [invite]
  }

  private func event(_ name: String, _ body: [String: Any]) {
    let id = body["id"] as? String ?? ""
    switch name {
    case "rowPress":
      if id == "leave" { confirmLeave() } else { choose(id) }
    case "rowAction":
      perform(id, body["actionId"] as? String ?? "")
    case "refresh":
      pulled = true
      refresh()
    case "noticeAction", "unavailableAction":
      refresh()
    default:
      break
    }
  }

  /// A tap offers the row's long-press actions as a sheet.
  private func choose(_ id: String) {
    let row = WorkspaceMembersSections.make(team ?? WorkspaceTeam(members: [], invitations: []), userId: userId,
      encrypted: encrypted, busy: busy).flatMap(\.rows).first { $0.id == id }
    guard let row, !row.menuActions.isEmpty else { return }
    let sheet = UIAlertController(title: row.title, message: row.subtitle.isEmpty ? nil : row.subtitle, preferredStyle: .actionSheet)
    // An alert action cannot carry a check, so the sheet omits the member's current role.
    for action in row.menuActions where action.symbol != "checkmark" {
      sheet.addAction(UIAlertAction(title: action.title, style: action.destructive ? .destructive : .default) { [weak self] _ in
        self?.perform(id, action.id)
      })
    }
    sheet.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    sheet.popoverPresentationController?.sourceView = list
    sheet.popoverPresentationController?.sourceRect = CGRect(x: list.bounds.midX, y: list.bounds.midY, width: 1, height: 1)
    present(sheet, animated: true)
  }

  private func perform(_ rowId: String, _ actionId: String) {
    guard let team else { return }
    if rowId.hasPrefix("invitation:"), let invitation = team.invitations.first(where: { "invitation:\($0.id)" == rowId }) {
      if actionId == "copy" {
        UIPasteboard.general.string = "\(SessionController.appShareOrigin)/invite/\(invitation.id)"
        LodyToastOverlay.shared.show(message: WorkspaceMembersSections.text("linkCopied"), kind: .neutral)
      } else if actionId == "withdraw" {
        write("withdrawFailed") { [service] in try await service.cancelInvitation(invitation.id) }
      }
      return
    }
    guard let member = team.members.first(where: { "member:\($0.id)" == rowId }) else { return }
    if actionId == "remove" {
      confirmRemove(member)
    } else if let role = WorkspaceTeamRole(rawValue: String(actionId.dropFirst("role:".count))), actionId.hasPrefix("role:"),
              member.displayRole != role.rawValue {
      write("roleFailed") { [service, workspaceId] in try await service.updateRole(workspaceId, member.id, role) }
    }
  }

  private func confirmRemove(_ member: WorkspaceTeamMember) {
    let alert = UIAlertController(
      title: WorkspaceMembersSections.text("removeTitle"), message: WorkspaceMembersSections.text("removeMessage"), preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: WorkspaceMembersSections.text("remove"), style: .destructive) { [weak self] _ in
      guard let self else { return }
      self.write("removeFailed") { [service, workspaceId] in try await service.remove(workspaceId, member.id) }
    })
    present(alert, animated: true)
  }

  private func confirmLeave() {
    guard let workspace else { return }
    let alert = UIAlertController(
      title: WorkspaceMembersSections.text("leaveTitle"),
      message: String.localizedStringWithFormat(WorkspaceMembersSections.text("leaveMessage"), workspace.name), preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: WorkspaceMembersSections.text("leaveConfirm"), style: .destructive) { [weak self] _ in
      self?.leave()
    })
    present(alert, animated: true)
  }

  private func leave() {
    guard !busy else { return }
    busy = true
    render()
    Task { [weak self, service, workspaceId] in
      do {
        try await service.leave(workspaceId)
        LodyToastOverlay.shared.show(message: WorkspaceMembersSections.text("left"), kind: .neutral)
        self?.close()
      } catch {
        LodyToastOverlay.shared.show(message: WorkspaceMembersSections.text("leaveFailed"), kind: .error)
        self?.busy = false
        self?.render()
      }
    }
  }

  /// Writes are never retried; a fresh read shows what the server kept, including after a failure.
  private func write(_ failure: String, _ body: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    busy = true
    render()
    Task { [weak self] in
      do { try await body() } catch {
        LodyToastOverlay.shared.show(message: WorkspaceMembersSections.text(failure), kind: .error)
      }
      guard let self else { return }
      self.busy = false
      self.refresh()
    }
  }

  private func invite() {
    guard let workspace, team?.canInvite(userId: userId, encrypted: encrypted) == true else { return }
    let form = WorkspaceInviteController(workspaceId: workspaceId, service: service)
    form.invited = { [weak self] in self?.refresh() }
    LodyShell.shared.presentNative(
      form, title: String.localizedStringWithFormat(WorkspaceMembersSections.text("inviteTitle"), workspace.name), detents: [0.5]
    )
  }

  private func close() {
    let page = parent ?? self
    guard let navigation = page.navigationController, let index = navigation.viewControllers.firstIndex(of: page), index > 0 else { return }
    navigation.popToViewController(navigation.viewControllers[index - 1], animated: true)
  }
}

@MainActor
final class WorkspaceInviteController: LodyFormController {
  var invited: (() -> Void)?
  private let workspaceId: String
  private let service: WorkspaceMembersService
  private var role = WorkspaceTeamRole.member
  private var busy = false
  private lazy var email = LodyFormField(id: "invite-email", label: text("email"), text: nil, limit: 320)
  private let rolePicker = UIButton.lodyFormPicker("invite-role")
  private lazy var roleGroup = LodyFormGroup(footer: hint, LodyFormRow(label: text("roleLabel"), content: rolePicker, picker: true))
  private lazy var cancelItem = Self.barButton(symbol: "xmark", label: String(localized: "common.cancel", bundle: .lody)) { [weak self] in
    self?.closeForm()
  }
  private lazy var inviteItem = Self.barButton(symbol: "paperplane", label: text("inviteAction"), prominent: true) { [weak self] in
    self?.submit()
  }

  init(workspaceId: String, service: WorkspaceMembersService) {
    self.workspaceId = workspaceId
    self.service = service
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private var hint: String { text(role == .admin ? "roleHintAdmin" : "roleHintMember") }

  override func viewDidLoad() {
    super.viewDidLoad()
    email.placeholder = text("emailPlaceholder")
    email.keyboardType = .emailAddress
    email.textContentType = .emailAddress
    email.autocapitalizationType = .none
    email.clearButtonMode = .whileEditing
    email.returnKeyType = .send
    email.changed = { [weak self] in self?.render() }
    email.addAction(UIAction { [weak self] _ in self?.submit() }, for: .editingDidEndOnExit)
    stack.addArrangedSubview(LodyFormGroup(LodyFormRow(label: text("email"), content: email)))
    stack.addArrangedSubview(roleGroup)
    render()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    email.becomeFirstResponder()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    header?.leftBarButtonItems = [cancelItem]
    header?.rightBarButtonItems = [inviteItem]
    render()
  }

  private var address: String { email.trimmed }
  private var valid: Bool { address.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil }

  private func render() {
    rolePicker.configuration?.title = text("role.\(role.rawValue)")
    rolePicker.menu = UIMenu(options: .singleSelection, children: WorkspaceTeamRole.allCases.map { option in
      UIAction(title: text("role.\(option.rawValue)"), state: option == role ? .on : .off) { [weak self] _ in
        self?.role = option
        self?.render()
      }
    })
    roleGroup.footer = hint
    inviteItem.isEnabled = !busy && valid
    cancelItem.isEnabled = !busy
    email.isEnabled = !busy
    rolePicker.isEnabled = !busy
  }

  private func submit() {
    guard !busy, valid else { return }
    busy = true
    render()
    Task { [weak self, service, workspaceId, address, role] in
      do {
        _ = try await service.invite(workspaceId, address, role)
        LodyToastOverlay.shared.show(message: WorkspaceMembersSections.text("invited"), kind: .success)
        self?.invited?()
        self?.closeForm()
      } catch {
        self?.busy = false
        self?.render()
        self?.failed(error)
      }
    }
  }

  private func failed(_ error: any Error) {
    guard (error as? AuthFailure)?.code == "free_workspace_member_limit_reached" else {
      return LodyToastOverlay.shared.show(message: text("inviteFailed"), kind: .error)
    }
    let alert = UIAlertController(title: text("limitTitle"), message: text("limitMessage"), preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .default))
    present(alert, animated: true)
  }

  private func text(_ key: String) -> String { WorkspaceMembersSections.text(key) }
}
