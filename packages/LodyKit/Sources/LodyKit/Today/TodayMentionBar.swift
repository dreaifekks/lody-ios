import LodyDesignSystem
import UIKit

/// Docked `@` mention panel for Today: 3 tabs (All / People / Conversations), >=44pt rows, never steals keyboard focus.
@MainActor
final class TodayMentionBar: UIView, UITableViewDataSource, UITableViewDelegate {
  enum Tab: Int, CaseIterable {
    case all = 0
    case people = 1
    case conversations = 2
  }

  enum Entry: Equatable {
    case member(WorkspaceMember)
    case session(SessionItem)
  }

  var onSelect: ((_ kind: String, _ id: String) -> Void)?
  var onDismiss: (() -> Void)?

  private let separator = UIView()
  private let segmented = UISegmentedControl()
  private let tableView = UITableView(frame: .zero, style: .plain)

  private var allMembers: [WorkspaceMember] = []
  private var allSessions: [SessionItem] = []
  private var source: SessionSource = .live
  private var query: String = ""
  private var hasOtherMembers = false
  private var activeTab: Tab = .all
  private var rows: [Entry] = []

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = TodayPalette.elevatedSurface
    layer.cornerRadius = 16
    layer.cornerCurve = .continuous
    layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
    clipsToBounds = true
    isHidden = true
    accessibilityIdentifier = "today-mention-bar"

    separator.backgroundColor = TodayPalette.separator
    separator.translatesAutoresizingMaskIntoConstraints = false
    addSubview(separator)

    segmented.translatesAutoresizingMaskIntoConstraints = false
    segmented.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.activeTab = self.tabForSelectedSegment()
      self.rebuildRows()
    }, for: .valueChanged)
    addSubview(segmented)

    tableView.backgroundColor = .clear
    tableView.dataSource = self
    tableView.delegate = self
    tableView.rowHeight = 48
    tableView.separatorInset = UIEdgeInsets(top: 0, left: 48, bottom: 0, right: 0)
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "MentionCell")
    tableView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(tableView)

    NSLayoutConstraint.activate([
      separator.topAnchor.constraint(equalTo: topAnchor),
      separator.leadingAnchor.constraint(equalTo: leadingAnchor),
      separator.trailingAnchor.constraint(equalTo: trailingAnchor),
      separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),

      segmented.topAnchor.constraint(equalTo: topAnchor, constant: 8),
      segmented.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      segmented.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      segmented.heightAnchor.constraint(equalToConstant: 32),

      tableView.topAnchor.constraint(equalTo: segmented.bottomAnchor, constant: 6),
      tableView.leadingAnchor.constraint(equalTo: leadingAnchor),
      tableView.trailingAnchor.constraint(equalTo: trailingAnchor),
      tableView.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(
    query: String?,
    members: [WorkspaceMember],
    sessions: [SessionItem],
    accountUserId: String,
    source: SessionSource
  ) {
    guard let query else {
      isHidden = true
      return
    }
    self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    self.allMembers = members
    self.allSessions = sessions.filter { !SessionRows.isTab($0) && !$0.archived }
    self.source = source
    let otherMembers = members.contains { $0.id != accountUserId }
    if otherMembers != hasOtherMembers || segmented.numberOfSegments == 0 {
      hasOtherMembers = otherMembers
      configureSegments()
    }
    rebuildRows()
    isHidden = rows.isEmpty && self.query.isEmpty
  }

  private func configureSegments() {
    segmented.removeAllSegments()
    if hasOtherMembers {
      segmented.insertSegment(withTitle: String(localized: "today.mention.tab.all", bundle: .lody), at: 0, animated: false)
      segmented.insertSegment(withTitle: String(localized: "today.mention.tab.people", bundle: .lody), at: 1, animated: false)
      segmented.insertSegment(withTitle: String(localized: "today.mention.tab.conversations", bundle: .lody), at: 2, animated: false)
      segmented.selectedSegmentIndex = activeTab.rawValue
      segmented.isHidden = false
    } else {
      segmented.insertSegment(withTitle: String(localized: "today.mention.tab.conversations", bundle: .lody), at: 0, animated: false)
      segmented.selectedSegmentIndex = 0
      activeTab = .conversations
      segmented.isHidden = true
    }
  }

  private func tabForSelectedSegment() -> Tab {
    guard hasOtherMembers else { return .conversations }
    return Tab(rawValue: segmented.selectedSegmentIndex) ?? .all
  }

  private func rebuildRows() {
    let q = query
    let matchedMembers = hasOtherMembers
      ? allMembers.filter { q.isEmpty || $0.name.localizedStandardContains(q) || $0.id.localizedStandardContains(q) }
      : []
    let matchedSessions = allSessions
      .filter { q.isEmpty || $0.title.localizedStandardContains(q) }
      .sorted { $0.activityAt > $1.activityAt }

    switch activeTab {
    case .all:
      rows = matchedMembers.prefix(4).map { .member($0) } + matchedSessions.prefix(8).map { .session($0) }
    case .people:
      rows = matchedMembers.map { .member($0) }
    case .conversations:
      rows = matchedSessions.prefix(20).map { .session($0) }
    }
    tableView.reloadData()
  }

  func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    rows.count
  }

  func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "MentionCell", for: indexPath)
    var config = UIListContentConfiguration.subtitleCell()
    config.textProperties.font = .dynamic(of: 15, weight: .medium)
    config.textProperties.color = TodayPalette.label
    config.textProperties.numberOfLines = 1
    config.secondaryTextProperties.font = .dynamic(of: 12)
    config.secondaryTextProperties.color = TodayPalette.secondaryLabel
    config.secondaryTextProperties.numberOfLines = 1

    switch rows[indexPath.row] {
    case .member(let member):
      config.text = member.name.isEmpty ? member.id : member.name
      config.secondaryText = String(localized: "today.mention.tab.people", bundle: .lody)
      config.image = UIImage(systemName: "person.crop.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18))
      config.imageProperties.tintColor = TodayPalette.accent
      cell.accessibilityIdentifier = "today-mention-member-\(member.id)"
    case .session(let session):
      config.text = session.title
      let resolved = TodaySessionStatusResolver.resolve(sessionId: session.id, source: source)
      config.secondaryText = LodyRelativeTime.compact(session.activityAt)
      let format = UIGraphicsImageRendererFormat()
      format.scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
      config.image = UIGraphicsImageRenderer(size: CGSize(width: 14, height: 14), format: format).image { ctx in
        traitCollection.performAsCurrent {
          TodayRowRenderer.drawSessionStatusIcon(resolved.status, in: CGRect(x: 1, y: 1, width: 12, height: 12), cgContext: ctx.cgContext)
        }
      }.withRenderingMode(.alwaysOriginal)
      cell.accessibilityIdentifier = "today-mention-session-\(session.id)"
    }
    cell.contentConfiguration = config
    cell.backgroundColor = .clear
    return cell
  }

  func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    switch rows[indexPath.row] {
    case .member(let member):
      onSelect?("member", member.id)
    case .session(let session):
      onSelect?("session", session.id)
    }
  }
}
