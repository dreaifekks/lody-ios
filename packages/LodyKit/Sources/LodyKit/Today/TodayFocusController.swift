import LodyCore
import LodyDesignSystem
import UIKit

/// Zoomed Focus View for either a single Day or a Node Subtree (locked spec 6.1A).
/// Lives on the same linear UIKit Navigation stack: Home -> Today Stream -> Focus Level(s) -> Session Detail.
@MainActor
final class TodayFocusController: UIViewController, UICollectionViewDelegateFlowLayout {
  private enum Item: Hashable {
    case breadcrumbs
    case heroTitle
    case node(String)
    case addChild
  }

  let store: TodayStore
  let date: String
  /// Nil means single-day focus; non-nil means zoomed into this node's subtree.
  let rootNodeId: String?

  private lazy var statusActions = StatusViewActions(source: store.source)
  private lazy var sessionActions = SessionActions(source: store.source)
  private let popoverPresenter = TodaySessionPopoverPresenter()
  private let dragController = TodayOutlineDragController()
  private let activeEditor = TodayActiveEditorView()
  private let keyboardToolbar = TodayKeyboardToolbar(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
  private let mentionBar = TodayMentionBar()
  private let batchBar = TodayBatchBar()

  private var collectionView: UICollectionView!
  private var dataSource: UICollectionViewDiffableDataSource<Int, Item>!
  private var deletedOverlay: UIView?

  private struct HeightCacheEntry {
    let text: String
    let mentions: [TodayMentionRef]
    let depth: Int
    let hasTodo: Bool
    let sessionVersion: Int
    let height: CGFloat
  }

  private var subtree: TodaySubtreeModel?
  private var rowsById: [String: TodayNodeRow] = [:]
  private var editingNodeId: String?
  private var editingHeroTitle = false
  private var pendingMentionRange: NSRange?
  private var selectedNodeIds: [String] = []
  private var dragHighlightDepth: Int?
  private var heightCache: [String: HeightCacheEntry] = [:]
  private var lastMeasuredWidth: CGFloat = 0
  private var hasAppearedOnce = false
  private var observers: [NSObjectProtocol] = []

  init(store: TodayStore, date: String, rootNodeId: String?) {
    self.store = store
    self.date = date
    self.rootNodeId = rootNodeId
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    observers.forEach(NotificationCenter.default.removeObserver)
    store.pinDate(date, pinned: false)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    store.pinDate(date, pinned: true)
    view.backgroundColor = TodayPalette.background
    view.accessibilityIdentifier = rootNodeId == nil ? "today-focus-day-\(date)" : "today-focus-node-\(rootNodeId!)"

    setupCollectionView()
    setupEditorAndOverlays()
    observeUpdates()
    refreshSubtree()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    let bottom = batchBar.isHidden ? 120 : max(120, batchBar.bounds.height - view.safeAreaInsets.bottom)
    if collectionView.contentInset.bottom != bottom { collectionView.contentInset.bottom = bottom }

    LodyScrollEdges.bind(collectionView, to: self)
    if abs(collectionView.bounds.width - lastMeasuredWidth) > 0.5 {
      lastMeasuredWidth = collectionView.bounds.width
      heightCache.removeAll()
      collectionView.collectionViewLayout.invalidateLayout()
    }
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    updateNavigationItems()
    if hasAppearedOnce {
      refreshSubtree()
    }
    hasAppearedOnce = true
  }

  // MARK: - Setup

  private func setupCollectionView() {
    let layout = UICollectionViewFlowLayout()
    layout.scrollDirection = .vertical
    layout.minimumLineSpacing = 0
    layout.minimumInteritemSpacing = 0

    collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    collectionView.backgroundColor = .clear
    collectionView.alwaysBounceVertical = true
    collectionView.alwaysBounceHorizontal = false
    collectionView.showsHorizontalScrollIndicator = false
    collectionView.keyboardDismissMode = .interactive
    collectionView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: 120, right: 0)
    collectionView.delegate = self
    collectionView.translatesAutoresizingMaskIntoConstraints = false
    collectionView.accessibilityIdentifier = "today-focus-list"
    collectionView.register(TodayBreadcrumbCell.self, forCellWithReuseIdentifier: TodayBreadcrumbCell.reuseId)
    collectionView.register(TodayHeroTitleCell.self, forCellWithReuseIdentifier: TodayHeroTitleCell.reuseId)
    collectionView.register(TodayRowCell.self, forCellWithReuseIdentifier: TodayRowCell.reuseId)
    collectionView.register(TodayAppendAreaCell.self, forCellWithReuseIdentifier: TodayAppendAreaCell.reuseId)
    view.addSubview(collectionView)

    NSLayoutConstraint.activate([
      collectionView.topAnchor.constraint(equalTo: view.topAnchor),
      collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    dataSource = UICollectionViewDiffableDataSource<Int, Item>(collectionView: collectionView) { [weak self] cv, indexPath, item in
      guard let self else { return UICollectionViewCell() }
      switch item {
      case .breadcrumbs:
        let cell = cv.dequeueReusableCell(withReuseIdentifier: TodayBreadcrumbCell.reuseId, for: indexPath) as! TodayBreadcrumbCell
        cell.configure(segments: self.breadcrumbSegments())
        cell.onTapSegment = { [weak self] target in self?.jumpToBreadcrumb(target) }
        cell.onTapEllipsis = { [weak self] in self?.presentAncestorJumpSheet() }
        return cell

      case .heroTitle:
        let cell = cv.dequeueReusableCell(withReuseIdentifier: TodayHeroTitleCell.reuseId, for: indexPath) as! TodayHeroTitleCell
        if let rootNodeId = self.rootNodeId, let root = self.subtree?.root {
          let isEditing = self.editingHeroTitle && self.editingNodeId == rootNodeId
          cell.configureNode(
            row: root,
            source: self.store.source,
            sessionSnapshot: self.store.sessionSnapshot,
            memberName: { self.store.memberName(for: $0) },
            isEditing: isEditing,
            availableWidth: cv.bounds.width,
            activeEditor: isEditing ? self.activeEditor : nil
          )
          cell.onTapText = { [weak self] offset in
            guard let self, let currentRoot = self.subtree?.root else { return }
            self.beginEditingHero(row: currentRoot, caretOffset: offset)
          }
          cell.onTapSessionMention = { [weak self] sessionId, sourceView in
            self?.presentSessionPopover(sessionId: sessionId, anchoredTo: sourceView)
          }
        } else {
          cell.configureDate(title: TodayDateHelper.displayTitle(for: self.date), subtitle: TodayDateHelper.displaySubtitle(for: self.date))
        }
        return cell

      case .node(let nodeId):
        let cell = cv.dequeueReusableCell(withReuseIdentifier: TodayRowCell.reuseId, for: indexPath) as! TodayRowCell
        guard let row = self.rowModel(nodeId) else { return cell }
        let isEditing = !self.editingHeroTitle && self.editingNodeId == nodeId
        let isSelected = self.selectedNodeIds.contains(nodeId)
        cell.configure(
          date: self.date,
          row: row,
          source: self.store.source,
          sessionSnapshot: self.store.sessionSnapshot,
          memberName: { self.store.memberName(for: $0) },
          isEditing: isEditing,
          isBlockSelected: isSelected,
          isMultiSelecting: !self.selectedNodeIds.isEmpty,
          highlightedGuideDepth: self.dragHighlightDepth,
          availableWidth: cv.bounds.width,
          activeEditor: isEditing ? self.activeEditor : nil
        )
        cell.onTapLeading = { [weak self] in
          guard let self, let current = self.rowModel(nodeId) else { return }
          self.handleLeadingTap(row: current)
        }
        cell.onTapTodo = { [weak self] in
          guard let self, let current = self.rowModel(nodeId) else { return }
          self.handleTodoTap(row: current)
        }
        cell.onTapBrowseText = { [weak self] offset in
          guard let self, let current = self.rowModel(nodeId) else { return }
          if !self.selectedNodeIds.isEmpty {
            self.toggleBatchSelection(nodeId: nodeId)
          } else {
            self.beginEditingRow(row: current, caretOffset: offset)
          }
        }
        cell.onTapBrowseSessionMention = { [weak self] sessionId, sourceView, _ in
          self?.presentSessionPopover(sessionId: sessionId, anchoredTo: sourceView)
        }
        cell.onTapBrowseMemberMention = { [weak self] userId in
          guard let self else { return }
          TodayCoordinator.shared.openStream(
            workspaceId: self.store.workspaceId,
            accountUserId: self.store.accountUserId,
            ownerUserId: userId,
            anchorDate: TodayDateHelper.localToday(),
            source: self.store.source,
            service: self.store.service,
            from: self
          )
        }
        return cell

      case .addChild:
        let cell = cv.dequeueReusableCell(withReuseIdentifier: TodayAppendAreaCell.reuseId, for: indexPath) as! TodayAppendAreaCell
        let placeholder = self.rootNodeId == nil
          ? String(localized: "today.placeholder.appendNote", bundle: .lody)
          : String(localized: "today.placeholder.addChild", bundle: .lody)
        cell.configure(placeholder: placeholder, identifier: "today-focus-add-child")
        cell.onTapAppend = { [weak self] in self?.insertFirstChild() }
        return cell
      }
    }

    dragController.attach(to: collectionView, container: view)
    dragController.isEditingActive = { [weak self] in self?.editingNodeId != nil }
    dragController.descriptorAt = { [weak self] indexPath in
      guard let self, let item = self.dataSource.itemIdentifier(for: indexPath),
            case .node(let nodeId) = item,
            let row = self.visibleRows().first(where: { $0.id == nodeId }) else { return nil }
      return TodayOutlineDragController.DragRowDescriptor(date: self.date, row: row, indexPath: indexPath)
    }
    dragController.dateAtPoint = { [weak self] _ in self?.date }
    dragController.visibleRowsForDate = { [weak self] _ in self?.visibleRows() ?? [] }
    dragController.frameForRow = { [weak self] _, nodeId in
      guard let self, let idx = self.dataSource.indexPath(for: .node(nodeId)) else { return nil }
      return self.collectionView.layoutAttributesForItem(at: idx)?.frame
    }
    dragController.selectedBlockIds = { [weak self] in self?.selectedNodeIds ?? [] }
    dragController.onOpenNodeMenu = { [weak self] descriptor, sourceView in
      self?.presentNodeMenu(row: descriptor.row, sourceView: sourceView)
    }
    dragController.onDragStateChanged = { [weak self] _, _, depth in
      self?.dragHighlightDepth = depth
      self?.collectionView.reloadData()
    }
    dragController.onCommitMove = { [weak self] _, _, ids, parentId, index in
      guard let self else { return }
      // Inside a zoomed subtree, depth 0 drops attach to `rootNodeId`.
      let resolvedParent = parentId ?? self.rootNodeId
      Task { @MainActor in
        _ = await self.store.runCommand(date: self.date, command: .moveTo(.init(ids: ids, parentId: resolvedParent, index: index)))
        self.refreshSubtree()
      }
    }
  }

  private func setupEditorAndOverlays() {
    activeEditor.source = store.source
    activeEditor.memberName = { [weak self] id in self?.store.memberName(for: id) }
    activeEditor.accessoryToolbar = keyboardToolbar

    activeEditor.onEditCommitted = { [weak self] nodeId, text, mentions, caret in
      guard let self else { return }
      let wireMentions = mentions.map { RuntimeContract.TodayMention(start: $0.start, kind: $0.kind, id: $0.id) }
      Task { @MainActor in
        _ = await self.store.runCommand(
          date: self.date,
          command: .editText(.init(nodeId: nodeId, text: text, mentions: wireMentions, caretOffset: caret))
        )
        self.refreshSubtree()
      }
    }
    activeEditor.onSplit = { [weak self] nodeId, offset in
      guard let self else { return }
      let intoChildren = self.editingHeroTitle && nodeId == self.rootNodeId
      Task { @MainActor in
        let result = await self.store.runCommand(
          date: self.date,
          command: .split(.init(nodeId: nodeId, offset: offset, intoChildren: intoChildren))
        )
        self.refreshSubtree(focus: result?.focusIntent)
      }
    }
    activeEditor.onEnterOnEmpty = { [weak self] nodeId in
      guard let self else { return }
      if self.editingHeroTitle && nodeId == self.rootNodeId {
        self.insertFirstChild()
        return
      }
      Task { @MainActor in
        let result = await self.store.runCommand(
          date: self.date,
          command: .enterOnEmpty(.init(nodeId: nodeId, within: self.rootNodeId))
        )
        self.refreshSubtree(focus: result?.focusIntent)
      }
    }
    activeEditor.onMergeWithPrevious = { [weak self] nodeId in
      guard let self, nodeId != self.rootNodeId else { return }
      Task { @MainActor in
        let result = await self.store.runCommand(
          date: self.date,
          command: .mergeWithPrevious(.init(nodeId: nodeId, within: self.rootNodeId))
        )
        self.refreshSubtree(focus: result?.focusIntent)
      }
    }
    activeEditor.onIndent = { [weak self] in self?.runEditingStructural(.indent) }
    activeEditor.onOutdent = { [weak self] in self?.runEditingStructural(.outdent) }
    activeEditor.onCycleTodo = { [weak self] in self?.runEditingStructural(.cycleTodo) }
    activeEditor.onUndo = { [weak self] in self?.tapUndo() }
    activeEditor.onRedo = { [weak self] in self?.tapRedo() }
    activeEditor.onPasteText = { [weak self] nodeId, offset, pasted in
      guard let self else { return }
      Task { @MainActor in
        let result = await self.store.runCommand(
          date: self.date,
          command: .pasteText(.init(positionKind: .text, nodeId: nodeId, offset: offset, text: pasted))
        )
        self.refreshSubtree(focus: result?.focusIntent)
      }
    }
    activeEditor.onSelectionMentionChanged = { [weak self] mention in
      guard let self else { return }
      let canFold = self.editingNodeId.flatMap { id in self.visibleRows().first { $0.id == id }?.hasChildren } ?? false
      self.keyboardToolbar.update(selectedSessionMention: mention?.kind == "session", canFold: canFold)
    }
    activeEditor.onMentionTriggerChanged = { [weak self] query, range in
      guard let self else { return }
      self.pendingMentionRange = range
      self.mentionBar.update(
        query: query,
        members: self.store.orderedMembers(),
        sessions: self.store.source.state.catalog.sessions,
        accountUserId: self.store.accountUserId,
        source: self.store.source
      )
    }
    activeEditor.onHeightChanged = { [weak self] in
      self?.heightCache.removeAll()
      UIView.performWithoutAnimation {
        self?.collectionView.collectionViewLayout.invalidateLayout()
      }
    }
    activeEditor.onEndEditing = { [weak self] in
      self?.finishEditing()
    }

    keyboardToolbar.onAction = { [weak self] action in
      self?.handleToolbarAction(action)
    }

    mentionBar.translatesAutoresizingMaskIntoConstraints = false
    mentionBar.onSelect = { [weak self] kind, id in
      guard let self, let nodeId = self.editingNodeId else { return }
      let replace = self.pendingMentionRange ?? NSRange(location: self.activeEditor.currentCaretOffset, length: 0)
      self.pendingMentionRange = nil
      self.mentionBar.isHidden = true
      self.activeEditor.flushPendingEditNow()
      Task { @MainActor in
        let result = await self.store.runCommand(
          date: self.date,
          command: .insertMention(.init(nodeId: nodeId, offset: replace.location, deleteCount: replace.length, kind: kind, id: id))
        )
        self.refreshSubtree(focus: result?.focusIntent)
      }
    }
    view.addSubview(mentionBar)

    batchBar.translatesAutoresizingMaskIntoConstraints = false
    batchBar.onAction = { [weak self] action in self?.handleBatchAction(action) }
    view.addSubview(batchBar)

    NSLayoutConstraint.activate([
      mentionBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      mentionBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      mentionBar.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
      mentionBar.heightAnchor.constraint(equalToConstant: 230),

      batchBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      batchBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      batchBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
  }

  private func observeUpdates() {
    observers.append(NotificationCenter.default.addObserver(forName: .lodyTodayPageUpdated, object: nil, queue: .main) { [weak self] note in
      guard let payload = note.object as? RuntimeContract.TodayPageSnapshotPayload else { return }
      MainActor.assumeIsolated {
        guard let self, payload.date == self.date, payload.userId == self.store.ownerUserId else { return }
        self.refreshSubtree()
      }
    })
  }

  private func refreshSubtree(focus: TodayFocusTarget? = nil) {
    if let rootNodeId {
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.subtree = await self.store.getSubtree(date: self.date, rootId: rootNodeId)
        self.render()
        if let focus { self.applyFocus(focus) }
      }
    } else {
      render()
      if let focus { applyFocus(focus) }
    }
  }

  private func render() {
    guard isViewLoaded else { return }
    if rootNodeId != nil, let subtree, !subtree.exists {
      showDeletedOverlay()
      return
    }
    deletedOverlay?.removeFromSuperview()
    deletedOverlay = nil
    collectionView.isHidden = false

    updateNavigationItems()
    var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
    snapshot.appendSections([0])
    var items: [Item] = [.breadcrumbs, .heroTitle]
    let rows = visibleRows()
    var nextIndex: [String: TodayNodeRow] = [:]
    nextIndex.reserveCapacity(rows.count)
    for row in rows {
      nextIndex[row.id] = row
    }
    rowsById = nextIndex
    items.append(contentsOf: rows.map { .node($0.id) })
    items.append(.addChild)
    snapshot.appendItems(items, toSection: 0)
    dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
      self?.reconfigureVisibleCells()
    }
  }

  private func reconfigureVisibleCells() {
    let sessionSnapshot = store.sessionSnapshot
    for cell in collectionView.visibleCells {
      guard let indexPath = collectionView.indexPath(for: cell),
            let item = dataSource.itemIdentifier(for: indexPath) else { continue }
      switch item {
      case .breadcrumbs:
        if let crumbCell = cell as? TodayBreadcrumbCell {
          crumbCell.configure(segments: breadcrumbSegments())
        }
      case .heroTitle:
        if let heroCell = cell as? TodayHeroTitleCell, rootNodeId != nil, let root = subtree?.root {
          let isEditing = editingHeroTitle && editingNodeId == root.id
          heroCell.configureNode(
            row: root,
            source: store.source,
            sessionSnapshot: sessionSnapshot,
            memberName: { self.store.memberName(for: $0) },
            isEditing: isEditing,
            availableWidth: collectionView.bounds.width,
            activeEditor: isEditing ? activeEditor : nil
          )
        }
      case .node(let nodeId):
        if let rowCell = cell as? TodayRowCell, let row = rowModel(nodeId) {
          let isEditing = !editingHeroTitle && editingNodeId == nodeId
          rowCell.configure(
            date: date,
            row: row,
            source: store.source,
            sessionSnapshot: sessionSnapshot,
            memberName: { self.store.memberName(for: $0) },
            isEditing: isEditing,
            isBlockSelected: selectedNodeIds.contains(nodeId),
            isMultiSelecting: !selectedNodeIds.isEmpty,
            highlightedGuideDepth: dragHighlightDepth,
            availableWidth: collectionView.bounds.width,
            activeEditor: isEditing ? activeEditor : nil
          )
        }
      case .addChild:
        break
      }
    }
  }

  private func showDeletedOverlay() {
    collectionView.isHidden = true
    guard deletedOverlay == nil else { return }
    var config = LodyEmptyConfiguration()
    config.image = UIImage(systemName: "trash")
    config.text = String(localized: "today.focus.deleted", bundle: .lody)
    config.button.title = String(localized: "common.back", bundle: .lody)
    config.buttonAction = { [weak self] in
      LodyShell.shared.close(from: self)
    }
    let stateView = LodyEmptyStateView(configuration: config)
    stateView.translatesAutoresizingMaskIntoConstraints = false
    stateView.accessibilityIdentifier = "today-focus-deleted"
    view.addSubview(stateView)
    NSLayoutConstraint.activate([
      stateView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      stateView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      stateView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      stateView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    deletedOverlay = stateView
  }

  private func visibleRows() -> [TodayNodeRow] {
    if rootNodeId != nil {
      return subtree?.visible ?? []
    }
    return store.pages[date]?.visible ?? []
  }

  private func rowModel(_ nodeId: String) -> TodayNodeRow? {
    rowsById[nodeId] ?? (rootNodeId == nil ? store.row(date: date, nodeId: nodeId) : visibleRows().first(where: { $0.id == nodeId }))
  }

  private func updateNavigationItems() {
    let navItem = (parent as? LodyPageController)?.navigationItem ?? navigationItem
    // Spec 6.1A: single-line `< Parent` nav bar; long-press `< Back` (backAction / ancestor sheet) jumps to any ancestor.
    if rootNodeId != nil {
      let parentLabel = subtree?.breadcrumbs.last.map {
        $0.text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
      }
      navItem.title = (parentLabel?.isEmpty == false ? parentLabel : TodayDateHelper.displayTitle(for: date))
    } else {
      navItem.title = TodayDateHelper.displayTitle(for: date)
    }

    if editingNodeId != nil {
      let page = store.pages[date]
      let done = UIBarButtonItem(title: String(localized: "common.done", bundle: .lody), style: .plain, target: self, action: #selector(tapDone))
      done.tintColor = TodayPalette.accent
      done.setTitleTextAttributes([
        .font: UIFont.systemFont(ofSize: 16, weight: .semibold),
        .foregroundColor: TodayPalette.accent,
      ], for: .normal)
      done.setTitleTextAttributes([
        .font: UIFont.systemFont(ofSize: 16, weight: .semibold),
        .foregroundColor: TodayPalette.accent.withAlphaComponent(0.55),
      ], for: .highlighted)
      done.accessibilityIdentifier = "today-nav-done"
      let redo = UIBarButtonItem(image: UIImage(systemName: "arrow.uturn.forward"), style: .plain, target: self, action: #selector(tapRedo))
      redo.isEnabled = subtree?.canRedo ?? page?.canRedo ?? false
      redo.accessibilityIdentifier = "today-nav-redo"
      let undo = UIBarButtonItem(image: UIImage(systemName: "arrow.uturn.backward"), style: .plain, target: self, action: #selector(tapUndo))
      undo.isEnabled = subtree?.canUndo ?? page?.canUndo ?? false
      undo.accessibilityIdentifier = "today-nav-undo"
      navItem.rightBarButtonItems = [done, redo, undo]
      return
    }

    let ancestorsButton = UIBarButtonItem(
      image: UIImage(systemName: "list.bullet.indent"),
      primaryAction: UIAction { [weak self] _ in self?.presentAncestorJumpSheet() }
    )
    ancestorsButton.accessibilityIdentifier = "today-focus-ancestors"
    ancestorsButton.accessibilityLabel = String(localized: "today.focus.jumpToAncestor", bundle: .lody)
    if HomeController.current?.isPinnedTodayNavigation(navigationController) == true {
      let unpin = TodayPinBarButton.make(pinned: true) { [weak self] in
        self?.activeEditor.flushPendingEditNow()
        self?.activeEditor.resignFocus()
        HomeController.current?.setTodayPinned(false)
      }
      navItem.rightBarButtonItems = [unpin, ancestorsButton]
    } else {
      navItem.rightBarButtonItems = [ancestorsButton]
    }
  }

  // MARK: - Breadcrumbs & Ancestor Jump (spec 6.1A)

  enum BreadcrumbTarget: Hashable {
    case stream
    case day
    case node(String)
  }

  struct BreadcrumbSegment: Hashable {
    let title: String
    let target: BreadcrumbTarget
    let isCurrent: Bool
  }

  private func breadcrumbSegments() -> [BreadcrumbSegment] {
    let streamTitle = String(localized: "today.title", bundle: .lody)
    let dayTitle = TodayDateHelper.displayTitle(for: date)
    var result: [BreadcrumbSegment] = [
      BreadcrumbSegment(title: streamTitle, target: .stream, isCurrent: false),
    ]
    if rootNodeId == nil || dayTitle != streamTitle {
      result.append(BreadcrumbSegment(title: dayTitle, target: .day, isCurrent: rootNodeId == nil))
    }
    if let rootNodeId {
      for crumb in subtree?.breadcrumbs ?? [] {
        let label = crumb.text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        result.append(BreadcrumbSegment(
          title: label.isEmpty ? String(localized: "today.node.untitled", bundle: .lody) : label,
          target: .node(crumb.id),
          isCurrent: false
        ))
      }
      if let root = subtree?.root {
        let label = root.text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        result.append(BreadcrumbSegment(
          title: label.isEmpty ? String(localized: "today.node.untitled", bundle: .lody) : label,
          target: .node(rootNodeId),
          isCurrent: true
        ))
      }
    }
    return result
  }

  private func jumpToBreadcrumb(_ target: BreadcrumbTarget) {
    activeEditor.resignFocus()
    guard let nav = (parent?.navigationController ?? navigationController) else { return }
    switch target {
    case .stream:
      if let streamPage = nav.viewControllers.first(where: { ($0 as? LodyPageController)?.children.first is TodayStreamController }) {
        nav.popToViewController(streamPage, animated: true)
      } else {
        nav.popToRootViewController(animated: true)
      }
    case .day:
      if rootNodeId == nil { return }
      if let dayPage = nav.viewControllers.first(where: { vc in
        guard let focus = (vc as? LodyPageController)?.children.first as? TodayFocusController else { return false }
        return focus.date == date && focus.rootNodeId == nil
      }) {
        nav.popToViewController(dayPage, animated: true)
      } else {
        let focus = TodayFocusController(store: store, date: date, rootNodeId: nil)
        LodyShell.shared.pushNative(focus, title: TodayDateHelper.displayTitle(for: date), from: self)
      }
    case .node(let id):
      guard id != rootNodeId else { return }
      if let existing = nav.viewControllers.first(where: { vc in
        guard let focus = (vc as? LodyPageController)?.children.first as? TodayFocusController else { return false }
        return focus.date == date && focus.rootNodeId == id
      }) {
        nav.popToViewController(existing, animated: true)
      } else {
        let focus = TodayFocusController(store: store, date: date, rootNodeId: id)
        LodyShell.shared.pushNative(focus, title: "", from: self)
      }
    }
  }

  private func presentAncestorJumpSheet() {
    let sheet = UIAlertController(title: String(localized: "today.focus.jumpToAncestor", bundle: .lody), message: nil, preferredStyle: .actionSheet)
    for segment in breadcrumbSegments() where !segment.isCurrent {
      sheet.addAction(UIAlertAction(title: segment.title, style: .default) { [weak self] _ in
        self?.jumpToBreadcrumb(segment.target)
      })
    }
    sheet.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    if let pop = sheet.popoverPresentationController {
      pop.sourceView = view
      pop.sourceRect = CGRect(x: view.bounds.midX, y: 64, width: 1, height: 1)
    }
    present(sheet, animated: true)
  }

  // MARK: - Editing & Actions

  private func beginEditingHero(row: TodayNodeRow, caretOffset: Int?) {
    editingHeroTitle = true
    editingNodeId = row.id
    let width = max(120, collectionView.bounds.width - 32)
    activeEditor.mount(date: date, row: row, maxWidth: width, caretOffset: caretOffset, font: .dynamic(of: 22, weight: .bold), becomeFirstResponder: true)
    keyboardToolbar.update(selectedSessionMention: false, canFold: false, canFocus: false)
    updateNavigationItems()
    collectionView.reloadData()
  }

  private func beginEditingRow(row: TodayNodeRow, caretOffset: Int?, toEnd: Bool = false) {
    editingHeroTitle = false
    editingNodeId = row.id
    let textWidth = TodayRowCell.textWidth(forCellWidth: collectionView.bounds.width, depth: row.depth, hasTodo: row.todo != nil)
    activeEditor.mount(date: date, row: row, maxWidth: textWidth, caretOffset: caretOffset, toEnd: toEnd, becomeFirstResponder: true)
    keyboardToolbar.update(selectedSessionMention: false, canFold: row.hasChildren, canFocus: true)
    updateNavigationItems()
    collectionView.reloadData()
  }

  private func finishEditing() {
    guard editingNodeId != nil else { return }
    activeEditor.flushPendingEditNow()
    editingNodeId = nil
    editingHeroTitle = false
    pendingMentionRange = nil
    mentionBar.isHidden = true
    activeEditor.removeFromSuperview()
    updateNavigationItems()
    collectionView.reloadData()
  }

  private func applyFocus(_ intent: TodayFocusTarget) {
    switch intent {
    case .caret(let nodeId, let offset, let toEnd):
      if nodeId == rootNodeId, let root = subtree?.root {
        beginEditingHero(row: root, caretOffset: offset)
      } else if let row = visibleRows().first(where: { $0.id == nodeId }) {
        beginEditingRow(row: row, caretOffset: offset, toEnd: toEnd)
      }
    case .blockSelect(let ids):
      guard !selectedNodeIds.isEmpty else { return }
      activeEditor.resignFocus()
      selectedNodeIds = ids
      batchBar.update(selectedCount: ids.count, canMoveToToday: date != store.localToday)
      collectionView.reloadData()
    }
  }

  private func insertFirstChild() {
    Task { @MainActor [weak self] in
      guard let self else { return }
      let result = await self.store.runCommand(date: self.date, command: .insertFirst(.init(text: "", parentId: self.rootNodeId)))
      self.refreshSubtree(focus: result?.focusIntent)
    }
  }

  private func handleLeadingTap(row: TodayNodeRow) {
    if !selectedNodeIds.isEmpty {
      toggleBatchSelection(nodeId: row.id)
      return
    }
    if row.hasChildren {
      toggleFold(row: row)
      return
    }
    activeEditor.resignFocus()
    let childFocus = TodayFocusController(store: store, date: date, rootNodeId: row.id)
    LodyShell.shared.pushNative(childFocus, title: "", from: self)
  }

  private func handleTodoTap(row: TodayNodeRow) {
    if !selectedNodeIds.isEmpty {
      toggleBatchSelection(nodeId: row.id)
      return
    }
    guard let todo = row.todo else { return }
    let nextState: RuntimeContract.TodayCommandSetTodoState = todo == .done ? .todo : .done
    Task { @MainActor [weak self] in
      guard let self else { return }
      _ = await self.store.runCommand(date: self.date, command: .setTodo(.init(ids: [row.id], state: nextState)))
      self.refreshSubtree()
    }
  }

  private func toggleFold(row: TodayNodeRow) {
    guard row.hasChildren else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      _ = await self.store.runCommand(date: self.date, command: .setCollapsed(.init(nodeId: row.id, collapsed: !row.collapsed)))
      self.refreshSubtree()
    }
  }

  private func handleToolbarAction(_ action: TodayKeyboardToolbar.Action) {
    switch action {
    case .openSelectedMention:
      if let mention = activeEditor.selectedMention, mention.kind == "session" {
        openConversation(sessionId: mention.id)
      }
    case .statusSelectedMention:
      if let mention = activeEditor.selectedMention, mention.kind == "session" {
        presentSessionPopover(sessionId: mention.id, anchoredTo: activeEditor)
      }
    case .indent: runEditingStructural(.indent)
    case .outdent: runEditingStructural(.outdent)
    case .cycleTodo: runEditingStructural(.cycleTodo)
    case .triggerMention: activeEditor.insertAtTrigger()
    case .moveUp: runEditingStructural(.moveUp)
    case .moveDown: runEditingStructural(.moveDown)
    case .newline: activeEditor.insertInlineNewline()
    case .focusNode:
      guard let id = editingNodeId, !editingHeroTitle else { return }
      activeEditor.flushPendingEditNow()
      activeEditor.resignFocus()
      let child = TodayFocusController(store: store, date: date, rootNodeId: id)
      LodyShell.shared.pushNative(child, title: "", from: self)
    case .toggleFold:
      guard let id = editingNodeId, !editingHeroTitle, let row = visibleRows().first(where: { $0.id == id }), row.hasChildren else { return }
      toggleFold(row: row)
    case .convertToTask:
      guard let id = editingNodeId, let row = (editingHeroTitle ? subtree?.root : visibleRows().first { $0.id == id }) else { return }
      activeEditor.flushPendingEditNow()
      activeEditor.resignFocus()
      presentConvertToTask(row: row)
    case .multiSelect:
      guard let id = editingNodeId, !editingHeroTitle else { return }
      activeEditor.resignFocus()
      selectedNodeIds = [id]
      batchBar.update(selectedCount: 1, canMoveToToday: date != store.localToday)
      collectionView.reloadData()
    case .nodeMenu:
      guard let id = editingNodeId, !editingHeroTitle, let row = visibleRows().first(where: { $0.id == id }) else { return }
      presentNodeMenu(row: row, sourceView: activeEditor)
    case .dismissKeyboard:
      activeEditor.resignFocus()
    }
  }

  private enum Shortcut { case indent, outdent, cycleTodo, moveUp, moveDown }

  private func runEditingStructural(_ shortcut: Shortcut) {
    guard let id = editingNodeId, !editingHeroTitle else { return }
    activeEditor.flushPendingEditNow()
    let command: RuntimeContract.TodayCommand
    switch shortcut {
    case .indent: command = .indent(.init(ids: [id]))
    case .outdent: command = .outdent(.init(ids: [id], within: rootNodeId))
    case .cycleTodo: command = .cycleTodo(.init(ids: [id]))
    case .moveUp: command = .moveUp(.init(ids: [id]))
    case .moveDown: command = .moveDown(.init(ids: [id]))
    }
    Task { @MainActor [weak self] in
      guard let self else { return }
      _ = await self.store.runCommand(date: self.date, command: command)
      self.refreshSubtree()
    }
  }

  private func toggleBatchSelection(nodeId: String) {
    if let idx = selectedNodeIds.firstIndex(of: nodeId) { selectedNodeIds.remove(at: idx) }
    else { selectedNodeIds.append(nodeId) }
    batchBar.update(selectedCount: selectedNodeIds.count, canMoveToToday: date != store.localToday)
    collectionView.reloadData()
  }

  private func handleBatchAction(_ action: TodayBatchBar.Action) {
    let ids = selectedNodeIds
    guard !ids.isEmpty else { batchBar.update(selectedCount: 0); return }
    switch action {
    case .done:
      selectedNodeIds = []
      batchBar.update(selectedCount: 0)
      collectionView.reloadData()
    case .cycleTodo:
      Task { _ = await store.runCommand(date: date, command: .cycleTodo(.init(ids: ids))); refreshSubtree() }
    case .indent:
      Task { _ = await store.runCommand(date: date, command: .indent(.init(ids: ids))); refreshSubtree() }
    case .outdent:
      Task { _ = await store.runCommand(date: date, command: .outdent(.init(ids: ids, within: rootNodeId))); refreshSubtree() }
    case .moveUp:
      Task { _ = await store.runCommand(date: date, command: .moveUp(.init(ids: ids))); refreshSubtree() }
    case .moveDown:
      Task { _ = await store.runCommand(date: date, command: .moveDown(.init(ids: ids))); refreshSubtree() }
    case .moveToToday:
      moveToToday(ids: ids, retainSelection: true)
    case .convertToTask:
      guard ids.count == 1, let row = visibleRows().first(where: { $0.id == ids[0] }) else { return }
      selectedNodeIds = []
      batchBar.update(selectedCount: 0)
      presentConvertToTask(row: row)
    case .copy:
      Task { @MainActor [weak self] in
        guard let self, let extracted = await self.store.extract(date: self.date, ids: ids) else { return }
        UIPasteboard.general.string = extracted.markdown
        LodyToastOverlay.shared.show(message: String(localized: "today.toast.copied", bundle: .lody), kind: .neutral)
        self.selectedNodeIds = []
        self.batchBar.update(selectedCount: 0)
        self.collectionView.reloadData()
      }
    case .delete:
      Task { @MainActor [weak self] in
        guard let self else { return }
        _ = await self.store.runCommand(date: self.date, command: .deleteNodes(.init(ids: ids, within: self.rootNodeId)))
        self.selectedNodeIds = []
        self.batchBar.update(selectedCount: 0)
        self.refreshSubtree()
      }
    }
  }

  private func moveToToday(ids: [String], retainSelection: Bool = false) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      if let destination = await store.moveAcross(date: date, targetDate: store.localToday, ids: ids, within: rootNodeId, sourceRows: visibleRows()) {
        if !retainSelection {
          handleBatchAction(.done)
          refreshSubtree()
          LodyToastOverlay.shared.show(message: String(localized: "today.toast.movedToToday", bundle: .lody), kind: .neutral)
          return
        }
        guard let navigationController,
              let streamHost = navigationController.viewControllers.last(where: {
                $0.children.contains { $0 is TodayStreamController }
              }) else { return }
        if let stream = streamHost.children.compactMap({ $0 as? TodayStreamController }).first,
           !selectedNodeIds.isEmpty, case .blockSelect(let ids)? = destination.focusIntent {
          stream.selectMovedBlocks(date: destination.date, nodeIds: ids)
        }
        navigationController.popToViewController(streamHost, animated: true)
      } else {
        LodyToastOverlay.shared.show(message: String(localized: "today.drag.crossDayDenied", bundle: .lody), kind: .warning)
      }
    }
  }

  private func presentNodeMenu(row: TodayNodeRow, sourceView: UIView) {
    let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
    sheet.addAction(UIAlertAction(title: String(localized: "today.action.focusNode", bundle: .lody), style: .default) { [weak self] _ in
      guard let self else { return }
      self.activeEditor.resignFocus()
      let child = TodayFocusController(store: self.store, date: self.date, rootNodeId: row.id)
      LodyShell.shared.pushNative(child, title: "", from: self)
    })
    sheet.addAction(UIAlertAction(title: String(localized: "today.toolbar.todo", bundle: .lody), style: .default) { [weak self] _ in
      guard let self else { return }
      Task { _ = await self.store.runCommand(date: self.date, command: .cycleTodo(.init(ids: [row.id]))); self.refreshSubtree() }
    })
    sheet.addAction(UIAlertAction(title: String(localized: "today.action.convertToTask", bundle: .lody), style: .default) { [weak self] _ in
      self?.presentConvertToTask(row: row)
    })
    if date != store.localToday, row.id != rootNodeId {
      sheet.addAction(UIAlertAction(title: String(localized: "today.action.moveToToday", bundle: .lody), style: .default) { [weak self] _ in
        self?.moveToToday(ids: [row.id])
      })
    }
    sheet.addAction(UIAlertAction(title: String(localized: "today.action.multiSelect", bundle: .lody), style: .default) { [weak self] _ in
      guard let self else { return }
      self.activeEditor.resignFocus()
      self.selectedNodeIds = [row.id]
      self.batchBar.update(selectedCount: 1, canMoveToToday: self.date != self.store.localToday)
      self.collectionView.reloadData()
    })
    sheet.addAction(UIAlertAction(title: String(localized: "today.action.delete", bundle: .lody), style: .destructive) { [weak self] _ in
      guard let self else { return }
      Task { _ = await self.store.runCommand(date: self.date, command: .deleteNodes(.init(ids: [row.id], within: self.rootNodeId))); self.refreshSubtree() }
    })
    sheet.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    if let pop = sheet.popoverPresentationController {
      pop.sourceView = sourceView
      pop.sourceRect = sourceView.bounds
    }
    present(sheet, animated: true)
  }

  private func presentSessionPopover(sessionId: String, anchoredTo view: UIView) {
    popoverPresenter.present(
      sessionId: sessionId,
      workspaceId: store.workspaceId,
      source: store.source,
      statusActions: statusActions,
      sessionActions: sessionActions,
      anchoredTo: view,
      hostController: self
    ) { [weak self] in
      self?.openConversation(sessionId: sessionId)
    }
  }

  private func openConversation(sessionId: String) {
    let state = store.source.state
    guard state.catalog.session(sessionId) != nil else { return }
    if HomeController.current?.isPinnedTodayNavigation(navigationController) == true, let home = HomeController.current {
      activeEditor.flushPendingEditNow()
      activeEditor.resignFocus()
      home.openSession(sessionId)
      return
    }
    let sessionVC = SessionController(sessionId: sessionId, source: store.source)
    LodyShell.shared.pushNative(sessionVC, title: "", from: self)
  }

  private func presentConvertToTask(row: TodayNodeRow) {
    let expectedText = row.text
    let expectedMentions = row.mentions.map { RuntimeContract.TodayMention(start: $0.start, kind: $0.kind, id: $0.id) }
    Task { @MainActor [weak self] in
      guard let self, let extracted = await self.store.extract(date: self.date, ids: [row.id], includeAncestors: true) else { return }
      let state = self.store.source.state
      var params = CreateSessionHostParams()
      params.userId = state.userId
      params.workspaceId = state.workspaceId
      params.projects = InboxSections.sortProjects(state.catalog.projects, sessions: state.catalog.sessions, sort: .activity)
        .filter { !SessionRows.isChat($0.id) }
        .map { CreateProject(id: $0.id, machineId: $0.machineId, name: $0.name, rootPath: $0.rootPath) }
      params.machineNames = state.catalog.machineNames
      params.machineOs = state.catalog.machineOs
      let crumbText = self.breadcrumbSegments().map(\.title).joined(separator: " \u{203A} ")
      let sheet = TodayConvertTaskController(
        breadcrumbText: crumbText,
        plainPrompt: extracted.markdown,
        promptWithAncestors: extracted.markdownWithAncestors,
        hostParams: params
      ) { [weak self] sessionId in
        guard let self else { return }
        _ = await self.store.runCommand(
          date: self.date,
          command: .convertToMention(.init(
            nodeId: row.id,
            kind: "session",
            id: sessionId,
            expectedText: expectedText,
            expectedMentions: expectedMentions
          ))
        )
        self.refreshSubtree()
        if HomeController.current?.isPinnedTodayNavigation(self.navigationController) == true {
          HomeController.current?.openSession(sessionId)
        }
        LodyToastOverlay.shared.show(
          message: String(localized: "today.toast.convertedToTask", bundle: .lody),
          kind: .neutral,
          actionTitle: String(localized: "today.toast.open", bundle: .lody)
        ) { [weak self] in
          self?.openConversation(sessionId: sessionId)
        }
      }
      LodyShell.shared.presentNative(sheet, title: String(localized: "today.action.convertToTask", bundle: .lody), detents: [0.85, 1], grabber: true, headerShown: false)
    }
  }

  @objc private func tapUndo() {
    activeEditor.flushPendingEditNow()
    Task { @MainActor [weak self] in
      guard let self else { return }
      let result = await self.store.runCommand(date: self.date, command: .undo(.init()))
      self.refreshSubtree(focus: result?.focusIntent)
    }
  }

  @objc private func tapRedo() {
    activeEditor.flushPendingEditNow()
    Task { @MainActor [weak self] in
      guard let self else { return }
      let result = await self.store.runCommand(date: self.date, command: .redo(.init()))
      self.refreshSubtree(focus: result?.focusIntent)
    }
  }

  @objc private func tapDone() {
    activeEditor.resignFocus()
  }

  // MARK: - CollectionView Sizing

  func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
    let width = max(1, collectionView.bounds.width)
    guard let item = dataSource.itemIdentifier(for: indexPath) else { return CGSize(width: width, height: 44) }
    switch item {
    case .breadcrumbs:
      return CGSize(width: width, height: 38)
    case .heroTitle:
      if let root = subtree?.root {
        if editingHeroTitle {
          return CGSize(width: width, height: max(52, activeEditor.measuredHeight(forWidth: width - 32) + 20))
        }
        let attr = TodayRowRenderer.attributedText(
          for: root,
          source: store.source,
          sessionSnapshot: store.sessionSnapshot,
          memberName: { self.store.memberName(for: $0) },
          maxCapsuleWidth: max(120, width - 32),
          font: .dynamic(of: 22, weight: .bold),
          traits: traitCollection,
          includeImages: false
        )
        let h = ceil(attr.boundingRect(with: CGSize(width: width - 32, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height)
        return CGSize(width: width, height: max(52, h + 24))
      }
      return CGSize(width: width, height: 68)
    case .addChild:
      return CGSize(width: width, height: 52)
    case .node(let nodeId):
      if !editingHeroTitle && editingNodeId == nodeId, let row = rowModel(nodeId) {
        let textWidth = TodayRowCell.textWidth(forCellWidth: width, depth: row.depth, hasTodo: row.todo != nil)
        return CGSize(
          width: width,
          height: max(TodayIndentMetrics.singleLineRowHeight, activeEditor.measuredHeight(forWidth: textWidth) + TodayIndentMetrics.rowVerticalPadding * 2)
        )
      }
      guard let row = rowModel(nodeId) else {
        return CGSize(width: width, height: TodayIndentMetrics.singleLineRowHeight)
      }
      let hasTodo = row.todo != nil
      let sessionVersion = row.mentions.isEmpty ? 0 : store.sessionSnapshotVersion
      if let cached = heightCache[nodeId],
         cached.text == row.text,
         cached.mentions == row.mentions,
         cached.depth == row.depth,
         cached.hasTodo == hasTodo,
         cached.sessionVersion == sessionVersion {
        return CGSize(width: width, height: cached.height)
      }
      let h = TodayRowCell.measureHeight(
        row: row,
        cellWidth: width,
        source: store.source,
        sessionSnapshot: store.sessionSnapshot,
        memberName: { self.store.memberName(for: $0) },
        traits: traitCollection
      )
      heightCache[nodeId] = HeightCacheEntry(
        text: row.text,
        mentions: row.mentions,
        depth: row.depth,
        hasTodo: hasTodo,
        sessionVersion: sessionVersion,
        height: h
      )
      return CGSize(width: width, height: h)
    }
  }
}

// MARK: - Breadcrumb Cell & Hero Title Cell (spec 6.1A)

@MainActor
private final class TodayBreadcrumbCell: UICollectionViewCell {
  static let reuseId = "TodayBreadcrumbCell"

  private let scrollView = UIScrollView()
  private let stack = UIStackView()
  var onTapSegment: ((TodayFocusController.BreadcrumbTarget) -> Void)?
  var onTapEllipsis: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    scrollView.showsHorizontalScrollIndicator = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(scrollView)

    stack.axis = .horizontal
    stack.alignment = .center
    stack.spacing = 4
    stack.translatesAutoresizingMaskIntoConstraints = false
    scrollView.addSubview(stack)

    NSLayoutConstraint.activate([
      scrollView.topAnchor.constraint(equalTo: contentView.topAnchor),
      scrollView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

      stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16),
      stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
      stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
      stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
    ])
    accessibilityIdentifier = "today-focus-breadcrumbs"
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(segments: [TodayFocusController.BreadcrumbSegment]) {
    stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    // Spec: collapse middle ancestors to "..." when > 5 segments.
    let displayed: [TodayFocusController.BreadcrumbSegment?]
    if segments.count > 5 {
      displayed = [segments[0], segments[1], nil, segments[segments.count - 2], segments[segments.count - 1]]
    } else {
      displayed = segments.map { Optional($0) }
    }
    for (idx, item) in displayed.enumerated() {
      if idx > 0 {
        let sep = UILabel()
        sep.text = "\u{203A}"
        sep.font = .dynamic(of: 13)
        sep.textColor = TodayPalette.tertiaryLabel
        sep.setContentHuggingPriority(.required, for: .horizontal)
        sep.setContentCompressionResistancePriority(.required, for: .horizontal)
        stack.addArrangedSubview(sep)
      }
      if let segment = item {
        let btn = UIButton(type: .system)
        var config = UIButton.Configuration.plain()
        config.title = String(segment.title.prefix(24))
        config.titleLineBreakMode = .byTruncatingTail
        config.baseForegroundColor = segment.isCurrent ? TodayPalette.label : TodayPalette.secondaryLabel
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
          var out = incoming
          out.font = .dynamic(of: 13, weight: segment.isCurrent ? .semibold : .regular)
          return out
        }
        btn.configuration = config
        btn.isEnabled = !segment.isCurrent
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        btn.addAction(UIAction { [weak self] _ in self?.onTapSegment?(segment.target) }, for: .touchUpInside)
        stack.addArrangedSubview(btn)
      } else {
        let ellipsis = UIButton(type: .system)
        ellipsis.setTitle("\u{2026}", for: .normal)
        ellipsis.setTitleColor(TodayPalette.secondaryLabel, for: .normal)
        ellipsis.titleLabel?.font = .dynamic(of: 13, weight: .semibold)
        ellipsis.setContentHuggingPriority(.required, for: .horizontal)
        ellipsis.setContentCompressionResistancePriority(.required, for: .horizontal)
        ellipsis.addAction(UIAction { [weak self] _ in self?.onTapEllipsis?() }, for: .touchUpInside)
        stack.addArrangedSubview(ellipsis)
      }
    }
  }
}

@MainActor
private final class TodayHeroTitleCell: UICollectionViewCell {
  static let reuseId = "TodayHeroTitleCell"

  private let dateTitleLabel = UILabel()
  private let nodeTextView = TodayBrowseTextView()
  private let subtitleLabel = UILabel()
  private let editorContainer = UIView()
  var onTapText: ((Int) -> Void)?
  var onTapSessionMention: ((String, UIView) -> Void)?
  private var currentNode: TodayNodeRow?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear

    dateTitleLabel.font = .dynamic(of: 22, weight: .bold)
    dateTitleLabel.textColor = TodayPalette.label
    dateTitleLabel.numberOfLines = 0
    dateTitleLabel.translatesAutoresizingMaskIntoConstraints = false

    nodeTextView.translatesAutoresizingMaskIntoConstraints = false
    nodeTextView.onTapCharacter = { [weak self] offset in
      self?.onTapText?(offset)
    }
    nodeTextView.onTapMention = { [weak self] kind, id, _ in
      guard let self, kind == "session" else { return }
      self.onTapSessionMention?(id, self.nodeTextView)
    }

    subtitleLabel.font = .dynamic(of: 13)
    subtitleLabel.textColor = TodayPalette.secondaryLabel
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

    editorContainer.isHidden = true
    editorContainer.translatesAutoresizingMaskIntoConstraints = false

    contentView.addSubview(dateTitleLabel)
    contentView.addSubview(nodeTextView)
    contentView.addSubview(subtitleLabel)
    contentView.addSubview(editorContainer)

    NSLayoutConstraint.activate([
      dateTitleLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
      dateTitleLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
      dateTitleLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),

      nodeTextView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
      nodeTextView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
      nodeTextView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
      nodeTextView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),

      subtitleLabel.topAnchor.constraint(equalTo: dateTitleLabel.bottomAnchor, constant: 2),
      subtitleLabel.leadingAnchor.constraint(equalTo: dateTitleLabel.leadingAnchor),
      subtitleLabel.trailingAnchor.constraint(equalTo: dateTitleLabel.trailingAnchor),

      editorContainer.topAnchor.constraint(equalTo: nodeTextView.topAnchor),
      editorContainer.leadingAnchor.constraint(equalTo: nodeTextView.leadingAnchor),
      editorContainer.trailingAnchor.constraint(equalTo: nodeTextView.trailingAnchor),
      editorContainer.bottomAnchor.constraint(equalTo: nodeTextView.bottomAnchor),
    ])
    accessibilityIdentifier = "today-focus-hero"
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configureDate(title: String, subtitle: String) {
    currentNode = nil
    editorContainer.isHidden = true
    nodeTextView.isHidden = true
    dateTitleLabel.isHidden = false
    subtitleLabel.isHidden = false
    dateTitleLabel.text = title
    subtitleLabel.text = subtitle
  }

  func configureNode(
    row: TodayNodeRow,
    source: SessionSource,
    sessionSnapshot: TodaySessionSnapshot? = nil,
    memberName: (String) -> String?,
    isEditing: Bool,
    availableWidth: CGFloat,
    activeEditor: TodayActiveEditorView?
  ) {
    currentNode = row
    dateTitleLabel.isHidden = true
    subtitleLabel.isHidden = true
    if isEditing, let activeEditor {
      nodeTextView.isHidden = true
      editorContainer.isHidden = false
      if activeEditor.superview !== editorContainer {
        activeEditor.removeFromSuperview()
        activeEditor.translatesAutoresizingMaskIntoConstraints = false
        editorContainer.addSubview(activeEditor)
        NSLayoutConstraint.activate([
          activeEditor.topAnchor.constraint(equalTo: editorContainer.topAnchor),
          activeEditor.bottomAnchor.constraint(equalTo: editorContainer.bottomAnchor),
          activeEditor.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor),
          activeEditor.trailingAnchor.constraint(equalTo: editorContainer.trailingAnchor),
        ])
      }
    } else {
      editorContainer.subviews.forEach { $0.removeFromSuperview() }
      editorContainer.isHidden = true
      nodeTextView.isHidden = false
      let rendered = TodayRowRenderer.render(
        for: row,
        source: source,
        sessionSnapshot: sessionSnapshot,
        memberName: memberName,
        maxCapsuleWidth: max(120, availableWidth - 32),
        font: .dynamic(of: 22, weight: .bold),
        traits: traitCollection
      )
      nodeTextView.apply(rendered: rendered)
    }
  }
}
