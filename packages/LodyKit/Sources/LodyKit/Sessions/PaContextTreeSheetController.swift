import LodyCore
import UIKit

/// Native Context Node Tree sheet for Hebi8 PA (`pa/line-tree`, `pa/line-expand`, `pa/line-pin`, `pa/line-fold`).
@MainActor
final class PaContextTreeSheetController: UITableViewController {
  private let service: PaService
  private let initialNodeId: String?

  private var tree: RuntimeContract.PaLineTreeResult?
  private var loading = false
  private var folding = false
  private var pinningNodeIds = Set<String>()
  private var expandedFoldIds = Set<String>()
  private var errorMessage: String?
  private var didJumpInitialNode = false

  private var displayedRows: [Row] = []
  private lazy var foldBarButton = UIBarButtonItem(
    title: String(localized: "pa.tree.foldButton", bundle: .lody),
    style: .plain,
    target: self,
    action: #selector(triggerManualFold)
  )

  private enum Row {
    case head(headTurns: Int, pinsCount: Int, maxPins: Int, inRound: Bool)
    case node(node: RuntimeContract.PaLineTreeNode, depth: Int, hasChildren: Bool, expanded: Bool)
    case empty(String)
  }

  init(service: PaService = .live, initialNodeId: String? = nil) {
    self.service = service
    self.initialNodeId = initialNodeId
    super.init(style: .insetGrouped)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  static func present(from presenter: UIViewController, service: PaService = .live, initialNodeId: String? = nil) {
    let sheet = PaContextTreeSheetController(service: service, initialNodeId: initialNodeId)
    let nav = UINavigationController(rootViewController: sheet)
    nav.modalPresentationStyle = .pageSheet
    if let presentation = nav.sheetPresentationController {
      presentation.detents = [.medium(), .large()]
      presentation.prefersGrabberVisible = true
      presentation.selectedDetentIdentifier = initialNodeId != nil ? .large : .medium
    }
    presenter.present(nav, animated: UIView.areAnimationsEnabled)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = String(localized: "pa.tree.title", bundle: .lody)
    view.accessibilityIdentifier = "pa-context-tree-sheet"
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
    tableView.rowHeight = UITableView.automaticDimension
    tableView.estimatedRowHeight = 64

    navigationItem.leftBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .close,
      target: self,
      action: #selector(closeSheet)
    )
    foldBarButton.accessibilityIdentifier = "pa-tree-fold-button"
    navigationItem.rightBarButtonItem = foldBarButton

    let refresh = UIRefreshControl()
    refresh.addTarget(self, action: #selector(reloadTree), for: .valueChanged)
    refreshControl = refresh

    reloadTree()
  }

  @objc private func closeSheet() {
    dismiss(animated: true)
  }

  @objc private func reloadTree() {
    guard !loading else { return }
    loading = true
    errorMessage = nil
    updateFoldButton()
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.loading = false
        self.refreshControl?.endRefreshing()
        self.updateFoldButton()
      }
      do {
        let result = try await self.service.lineTree()
        self.tree = result
        self.prepareInitialExpansion(result)
        self.rebuildRows()
        self.tableView.reloadData()
        self.openInitialNodeIfNeeded(result)
      } catch {
        self.errorMessage = error.localizedDescription
        self.rebuildRows()
        self.tableView.reloadData()
      }
    }
  }

  private func prepareInitialExpansion(_ result: RuntimeContract.PaLineTreeResult) {
    guard let targetId = initialNodeId, !targetId.isEmpty else { return }
    let byId = Dictionary(uniqueKeysWithValues: result.nodes.map { ($0.id, $0) })
    var cursor = byId[targetId]?.parentFoldId
    var visited = Set<String>()
    while let parentId = cursor, !parentId.isEmpty, visited.insert(parentId).inserted {
      expandedFoldIds.insert(parentId)
      cursor = byId[parentId]?.parentFoldId
    }
  }

  private func openInitialNodeIfNeeded(_ result: RuntimeContract.PaLineTreeResult) {
    guard !didJumpInitialNode, let targetId = initialNodeId, !targetId.isEmpty,
          let node = result.nodes.first(where: { $0.id == targetId }) else { return }
    didJumpInitialNode = true
    pushNodeDetail(node)
  }

  private func updateFoldButton() {
    if folding {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.startAnimating()
      navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
      return
    }
    navigationItem.rightBarButtonItem = foldBarButton
    let canFold = (tree?.headTurns ?? 0) > 0 && tree?.inRound != true && !loading
    foldBarButton.isEnabled = canFold
  }

  @objc private func triggerManualFold() {
    guard !folding, let tree, tree.headTurns > 0, !tree.inRound else { return }
    folding = true
    updateFoldButton()
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.folding = false
        self.updateFoldButton()
      }
      do {
        let res = try await self.service.lineFold(.init(trigger: .manual))
        if res.ok {
          LodyToastOverlay.shared.show(
            message: String(localized: "pa.tree.foldSuccess", bundle: .lody),
            kind: .neutral
          )
          self.reloadTree()
        } else {
          let fallback = String(localized: "pa.tree.foldFailed", bundle: .lody)
          LodyToastOverlay.shared.show(message: res.reason ?? fallback, kind: .error)
        }
      } catch {
        LodyToastOverlay.shared.show(
          message: String(localized: "pa.tree.foldFailed", bundle: .lody),
          kind: .error
        )
      }
    }
  }

  @discardableResult
  private func performTogglePin(_ node: RuntimeContract.PaLineTreeNode) async -> Bool? {
    guard !pinningNodeIds.contains(node.id) else { return nil }
    let nextPinned = !node.pinned
    pinningNodeIds.insert(node.id)
    tableView.reloadData()
    defer {
      pinningNodeIds.remove(node.id)
      tableView.reloadData()
    }
    do {
      let res = try await service.linePin(.init(nodeId: node.id, pinned: nextPinned))
      if var current = tree {
        current.pins = res.pins
        current.maxPins = res.maxPins
        let pinSet = Set(res.pins)
        current.nodes = current.nodes.map { item in
          var copy = item
          copy.pinned = pinSet.contains(item.id)
          return copy
        }
        tree = current
        rebuildRows()
      }
      return res.pinned
    } catch {
      LodyToastOverlay.shared.show(
        message: String(localized: "pa.tree.pinFailed", bundle: .lody),
        kind: .error
      )
      return nil
    }
  }

  private func togglePin(_ node: RuntimeContract.PaLineTreeNode) {
    Task { @MainActor [weak self] in
      _ = await self?.performTogglePin(node)
    }
  }

  private func rebuildRows() {
    displayedRows = []
    if let errorMessage, tree == nil {
      displayedRows = [.empty(errorMessage)]
      return
    }
    guard let tree else {
      displayedRows = [.empty(String(localized: "pa.tree.loading", bundle: .lody))]
      return
    }
    displayedRows.append(.head(
      headTurns: tree.headTurns,
      pinsCount: tree.pins.count,
      maxPins: tree.maxPins,
      inRound: tree.inRound
    ))

    let nodeIds = Set(tree.nodes.map(\.id))
    let childrenByParent = Dictionary(
      grouping: tree.nodes.filter {
        guard let parentId = $0.parentFoldId else { return false }
        return nodeIds.contains(parentId)
      }
    ) { $0.parentFoldId ?? "" }
    let topNodes = tree.nodes
      .filter {
        guard let parentId = $0.parentFoldId else { return true }
        return !nodeIds.contains(parentId)
      }
      .sorted { lhs, rhs in
        if lhs.seq != rhs.seq { return lhs.seq > rhs.seq }
        return lhs.id > rhs.id
      }

    if topNodes.isEmpty {
      displayedRows.append(.empty(String(localized: "pa.tree.noNodes", bundle: .lody)))
      return
    }

    var visited = Set<String>()
    func appendNode(_ node: RuntimeContract.PaLineTreeNode, depth: Int) {
      guard visited.insert(node.id).inserted else { return }
      let children = (childrenByParent[node.id] ?? []).sorted { lhs, rhs in
        if lhs.seq != rhs.seq { return lhs.seq > rhs.seq }
        return lhs.id > rhs.id
      }
      let isFold = node.kind == .fold && !children.isEmpty
      let expanded = isFold && expandedFoldIds.contains(node.id)
      displayedRows.append(.node(node: node, depth: depth, hasChildren: isFold, expanded: expanded))
      if expanded {
        for child in children {
          appendNode(child, depth: depth + 1)
        }
      }
    }

    for node in topNodes {
      appendNode(node, depth: 0)
    }
  }

  private func pushNodeDetail(_ node: RuntimeContract.PaLineTreeNode) {
    let detail = PaContextNodeDetailController(
      node: node,
      service: service,
      onTogglePin: { [weak self] target in
        await self?.performTogglePin(target)
      }
    )
    navigationController?.pushViewController(detail, animated: true)
  }

  // MARK: - UITableViewDataSource & Delegate

  override func numberOfSections(in tableView: UITableView) -> Int {
    guard tree != nil else { return 1 }
    return 2
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    guard tree != nil else { return displayedRows.count }
    if section == 0 { return 1 }
    return max(0, displayedRows.count - 1)
  }

  override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    guard tree != nil else { return nil }
    if section == 0 { return nil }
    return String(localized: "pa.tree.sectionHistory", bundle: .lody)
  }

  private func row(at indexPath: IndexPath) -> Row {
    guard tree != nil else { return displayedRows[indexPath.row] }
    if indexPath.section == 0 { return displayedRows[0] }
    return displayedRows[indexPath.row + 1]
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
    cell.accessoryView = nil
    cell.accessoryType = .none
    cell.selectionStyle = .default

    switch row(at: indexPath) {
    case .head(let headTurns, let pinsCount, let maxPins, let inRound):
      var config = cell.defaultContentConfiguration()
      config.image = UIImage(systemName: "circle.fill")
      config.imageProperties.tintColor = inRound ? .systemOrange : .systemGreen
      config.imageProperties.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)
      config.text = String(localized: "pa.tree.currentHead", bundle: .lody)
      config.textProperties.font = .preferredFont(forTextStyle: .headline)
      let turnsLabel = String.localizedStringWithFormat(
        String(localized: "pa.tree.headTurns", bundle: .lody),
        headTurns
      )
      let pinsLabel = String.localizedStringWithFormat(
        String(localized: "pa.tree.pinsQuota", bundle: .lody),
        pinsCount,
        maxPins
      )
      var subtitleParts = [turnsLabel, pinsLabel]
      if inRound {
        subtitleParts.append(String(localized: "pa.tree.inRound", bundle: .lody))
      }
      config.secondaryText = subtitleParts.joined(separator: "  ·  ")
      config.secondaryTextProperties.color = .secondaryLabel
      cell.contentConfiguration = config
      cell.selectionStyle = .none

    case .empty(let message):
      var config = cell.defaultContentConfiguration()
      config.text = message
      config.textProperties.color = .secondaryLabel
      config.textProperties.alignment = .center
      cell.contentConfiguration = config
      cell.selectionStyle = errorMessage != nil ? .default : .none

    case .node(let node, let depth, let hasChildren, let expanded):
      var config = cell.defaultContentConfiguration()
      let titleText = node.title.trimmingCharacters(in: .whitespacesAndNewlines)
      config.text = titleText.isEmpty ? node.id : titleText
      config.textProperties.font = .preferredFont(forTextStyle: depth > 0 ? .subheadline : .body)
      config.textProperties.numberOfLines = 1
      let count = node.turnCount ?? node.coveredTurns ?? 0
      let countStr = String.localizedStringWithFormat(
        String(localized: "pa.tree.nodeTurns", bundle: .lody),
        count
      )
      let summaryPreview = node.summary
        .components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
      config.secondaryText = summaryPreview.isEmpty ? countStr : "\(countStr) · \(summaryPreview)"
      config.secondaryTextProperties.color = .secondaryLabel
      config.secondaryTextProperties.numberOfLines = 2
      if hasChildren {
        config.image = UIImage(systemName: expanded ? "chevron.down.circle.fill" : "chevron.right.circle")
        config.imageProperties.tintColor = .lodyAccent
      } else {
        config.image = UIImage(systemName: node.kind == .fold ? "folder" : "doc.text")
        config.imageProperties.tintColor = .secondaryLabel
      }
      config.directionalLayoutMargins.leading = 16 + CGFloat(min(depth, 4)) * 18
      cell.contentConfiguration = config

      // Icon-only Pin toggle button (44x44 touch target).
      let pinButton = UIButton(type: .system)
      pinButton.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
      let pinIconName = node.pinned ? "pin.fill" : "pin"
      pinButton.setImage(
        UIImage(systemName: pinIconName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)),
        for: .normal
      )
      pinButton.tintColor = node.pinned ? .lodyAccent : .tertiaryLabel
      pinButton.isEnabled = !pinningNodeIds.contains(node.id)
      pinButton.accessibilityIdentifier = "pa-tree-pin:" + node.id
      pinButton.accessibilityLabel = node.pinned
        ? String(localized: "pa.tree.unpin", bundle: .lody)
        : String(localized: "pa.tree.pin", bundle: .lody)
      pinButton.addAction(UIAction { [weak self] _ in
        self?.togglePin(node)
      }, for: .touchUpInside)
      cell.accessoryView = pinButton
      cell.accessibilityIdentifier = "pa-tree-node:" + node.id
    }
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    switch row(at: indexPath) {
    case .head:
      break
    case .empty:
      if errorMessage != nil { reloadTree() }
    case .node(let node, _, let hasChildren, let expanded):
      if hasChildren {
        if expanded {
          expandedFoldIds.remove(node.id)
        } else {
          expandedFoldIds.insert(node.id)
        }
        rebuildRows()
        tableView.reloadData()
      } else {
        pushNodeDetail(node)
      }
    }
  }
}

/// Detail view for an expanded PA Context Tree node showing full summary and paginated raw turns (`pa/line-expand`).
@MainActor
private final class PaContextNodeDetailController: UITableViewController {
  private var node: RuntimeContract.PaLineTreeNode
  private let service: PaService
  private let onTogglePin: @MainActor (RuntimeContract.PaLineTreeNode) async -> Bool?

  private var turns: [RuntimeContract.PaExpandedSegmentTurn] = []
  private var foldChildren: [RuntimeContract.PaExpandedFoldChild] = []
  private var hasMore = false
  private var nextOffset: Int?
  private var nextCharOffset: Int?
  private var loading = false
  private var pinning = false
  private var pinMutationVersion = 0
  private var errorMessage: String?

  init(
    node: RuntimeContract.PaLineTreeNode,
    service: PaService,
    onTogglePin: @escaping @MainActor (RuntimeContract.PaLineTreeNode) async -> Bool?
  ) {
    self.node = node
    self.service = service
    self.onTogglePin = onTogglePin
    super.init(style: .insetGrouped)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    let trimmed = node.title.trimmingCharacters(in: .whitespacesAndNewlines)
    title = trimmed.isEmpty ? node.id : trimmed
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "detailCell")
    tableView.rowHeight = UITableView.automaticDimension
    tableView.estimatedRowHeight = 60
    updatePinButton()
    loadPage(reset: true)
  }

  private func updatePinButton() {
    let icon = UIImage(systemName: node.pinned ? "pin.fill" : "pin")
    let button = UIBarButtonItem(
      image: icon,
      style: .plain,
      target: self,
      action: #selector(handlePinTap)
    )
    button.isEnabled = !pinning
    button.tintColor = node.pinned ? .lodyAccent : .secondaryLabel
    navigationItem.rightBarButtonItem = button
  }

  @objc private func handlePinTap() {
    guard !pinning else { return }
    let snapshot = node
    pinning = true
    pinMutationVersion += 1
    updatePinButton()
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.pinning = false
        self.updatePinButton()
      }
      if let confirmedPinned = await self.onTogglePin(snapshot) {
        self.pinMutationVersion += 1
        self.node.pinned = confirmedPinned
      }
    }
  }

  private func loadPage(reset: Bool) {
    guard !loading else { return }
    loading = true
    errorMessage = nil
    tableView.reloadData()
    let offset = reset ? 0 : (nextOffset ?? turns.count)
    let charOffset = reset ? nil : nextCharOffset
    let capturedPinVersion = pinMutationVersion
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.loading = false
        self.tableView.reloadData()
      }
      do {
        let res = try await self.service.lineExpand(
          .init(nodeId: self.node.id, offset: offset, limit: 20, charOffset: charOffset)
        )
        if self.pinMutationVersion == capturedPinVersion && !self.pinning {
          self.node.pinned = res.pinned
        }
        if let expandedSummary = res.summary, !expandedSummary.isEmpty {
          self.node.summary = expandedSummary
        }
        self.updatePinButton()
        if reset {
          self.turns = res.turns ?? []
          self.foldChildren = res.children ?? []
        } else {
          if let moreTurns = res.turns { self.turns.append(contentsOf: moreTurns) }
          if let moreChildren = res.children { self.foldChildren.append(contentsOf: moreChildren) }
        }
        self.hasMore = res.hasMore
        self.nextOffset = res.nextOffset
        self.nextCharOffset = res.nextCharOffset
      } catch {
        self.errorMessage = error.localizedDescription
      }
    }
  }

  override func numberOfSections(in tableView: UITableView) -> Int { 2 }

  override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    if section == 0 { return String(localized: "pa.tree.sectionSummary", bundle: .lody) }
    return String(localized: "pa.tree.sectionRawTurns", bundle: .lody)
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    if section == 0 { return 1 }
    let count = !turns.isEmpty ? turns.count : foldChildren.count
    if count == 0 { return 1 }
    return count + (hasMore ? 1 : 0)
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "detailCell", for: indexPath)
    cell.selectionStyle = .none
    var config = cell.defaultContentConfiguration()

    if indexPath.section == 0 {
      config.text = node.summary.isEmpty ? node.id : node.summary
      config.textProperties.numberOfLines = 0
      if !node.tags.isEmpty {
        config.secondaryText = node.tags.joined(separator: "  ·  ")
        config.secondaryTextProperties.color = .secondaryLabel
      }
      cell.contentConfiguration = config
      return cell
    }

    let itemCount = !turns.isEmpty ? turns.count : foldChildren.count
    if itemCount == 0 {
      if loading {
        config.text = String(localized: "pa.tree.loading", bundle: .lody)
      } else if let errorMessage {
        config.text = errorMessage + " - " + String(localized: "pa.tree.retry", bundle: .lody)
        config.textProperties.color = .lodyAccent
        cell.selectionStyle = .default
      } else {
        config.text = String(localized: "pa.tree.noRawTurns", bundle: .lody)
      }
      config.textProperties.alignment = .center
      config.textProperties.color = errorMessage != nil ? .lodyAccent : .secondaryLabel
      cell.contentConfiguration = config
      return cell
    }

    if indexPath.row == itemCount {
      config.text = loading
        ? String(localized: "pa.tree.loading", bundle: .lody)
        : String(localized: "pa.tree.loadMore", bundle: .lody)
      config.textProperties.alignment = .center
      config.textProperties.color = .lodyAccent
      cell.selectionStyle = loading ? .none : .default
      cell.contentConfiguration = config
      return cell
    }

    if !turns.isEmpty {
      let turn = turns[indexPath.row]
      let roleName: String
      if turn.role == .user {
        roleName = String(localized: "pa.reply.authorYou", bundle: .lody)
      } else if turn.role == .assistant {
        roleName = "Hebi8"
      } else {
        roleName = "System"
      }
      config.text = "\(roleName)  ·  \(turn.timestamp)"
      config.textProperties.font = .preferredFont(forTextStyle: .caption1)
      config.textProperties.color = .secondaryLabel
      config.secondaryText = turn.text
      config.secondaryTextProperties.font = .preferredFont(forTextStyle: .body)
      config.secondaryTextProperties.color = .label
      config.secondaryTextProperties.numberOfLines = 0
    } else {
      let child = foldChildren[indexPath.row]
      config.text = child.title ?? child.id
      config.secondaryText = child.summary ?? ""
      config.secondaryTextProperties.numberOfLines = 0
      config.secondaryTextProperties.color = .secondaryLabel
    }
    cell.contentConfiguration = config
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    guard indexPath.section == 1 else { return }
    let itemCount = !turns.isEmpty ? turns.count : foldChildren.count
    if itemCount == 0 && errorMessage != nil {
      loadPage(reset: true)
    } else if indexPath.row == itemCount && hasMore && !loading {
      loadPage(reset: false)
    }
  }
}
