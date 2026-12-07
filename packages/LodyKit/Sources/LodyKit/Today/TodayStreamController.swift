import LodyCore
import LodyDesignSystem
import UIKit

/// Main Today daily stream page (locked specs 1A, 2A, 3B, 4A, 5A, 6.1A, 6.2A, 7.1B, 7.2A).
@MainActor
final class TodayStreamController: UIViewController, UICollectionViewDelegateFlowLayout {
  private enum Item: Hashable {
    case dayHeader(String)
    case node(date: String, nodeId: String)
    case appendArea(String)
  }

  let store: TodayStore
  var pinState: TodayPinState? {
    didSet {
      if isViewLoaded { updateNavigationItems() }
    }
  }
  private lazy var statusActions = StatusViewActions(source: store.source)
  private lazy var sessionActions = SessionActions(source: store.source)
  private let popoverPresenter = TodaySessionPopoverPresenter()
  private let dragController = TodayOutlineDragController()
  private let activeEditor = TodayActiveEditorView()
  private let keyboardToolbar = TodayKeyboardToolbar(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
  private let mentionBar = TodayMentionBar()
  private let batchBar = TodayBatchBar()

  private let memberBanner = UIView()
  private let memberBannerLabel = UILabel()
  private let memberBannerButton = UIButton(type: .system)
  private var memberBannerHeightConstraint: NSLayoutConstraint!

  private let backToTodayButton = UIButton(type: .system)
  private var collectionView: UICollectionView!
  private var dataSource: UICollectionViewDiffableDataSource<String, Item>!
  private var lockOverlay: UIView?

  private struct HeightCacheEntry {
    let text: String
    let mentions: [TodayMentionRef]
    let depth: Int
    let hasTodo: Bool
    let sessionVersion: Int
    let height: CGFloat
  }

  private var editingTarget: (date: String, nodeId: String)?
  private var pendingMentionRange: NSRange?
  private var selectedDateForBatch: String?
  private var selectedNodeIds: [String] = []
  private var draggingDate: String?
  private var dragHighlight: (date: String, depth: Int?)?
  private var heightCache: [String: HeightCacheEntry] = [:]
  private var lastMeasuredWidth: CGFloat = 0
  private var isViewVisible = false
  private var pendingChange = TodayStore.Change()

  init(store: TodayStore) {
    self.store = store
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "today.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    store.dispose()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = TodayPalette.background
    view.accessibilityIdentifier = "today-stream-page"

    setupMemberBanner()
    setupCollectionView()
    setupEditorAndOverlays()
    setupBackToTodayPill()
    wireStore()
    updateNavigationItems()

    lodyObserveTraitChanges([.userInterfaceStyle, .preferredContentSizeCategory]) { (vc: TodayStreamController, _: UITraitCollection) in
      vc.heightCache.removeAll()
      vc.applySnapshot(animating: false, changedDates: nil)
    }
    store.start()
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
    isViewVisible = true
    updateNavigationItems()
    if !pendingChange.isEmpty {
      let change = pendingChange
      pendingChange = TodayStore.Change()
      handleStoreChange(change)
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if editingTarget != nil {
      activeEditor.flushPendingEditNow()
      activeEditor.resignFocus()
    }
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    isViewVisible = false
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    if parent != nil, isViewLoaded {
      updateNavigationItems()
    }
  }

  // MARK: - Setup

  private func setupMemberBanner() {
    memberBanner.backgroundColor = TodayPalette.memberBannerFill
    memberBanner.clipsToBounds = true
    memberBanner.translatesAutoresizingMaskIntoConstraints = false
    memberBanner.accessibilityIdentifier = "today-other-member-banner"
    view.addSubview(memberBanner)

    memberBannerLabel.font = .dynamic(of: 13, weight: .medium)
    memberBannerLabel.textColor = TodayPalette.label
    memberBannerLabel.numberOfLines = 1
    memberBannerLabel.lineBreakMode = .byTruncatingTail

    var btnConfig = UIButton.Configuration.filled()
    btnConfig.title = String(localized: "today.member.backToMine", bundle: .lody)
    btnConfig.cornerStyle = .capsule
    btnConfig.baseBackgroundColor = TodayPalette.accent
    btnConfig.baseForegroundColor = TodayPalette.onAccent
    btnConfig.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
    btnConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = .systemFont(ofSize: 12, weight: .semibold)
      return out
    }
    memberBannerButton.configuration = btnConfig
    memberBannerButton.accessibilityIdentifier = "today-back-to-mine"
    memberBannerButton.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.exitEditAndSelection()
      self.store.switchOwner(to: self.store.accountUserId)
    }, for: .touchUpInside)

    let row = UIStackView(arrangedSubviews: [memberBannerLabel, UIView(), memberBannerButton])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 8
    row.translatesAutoresizingMaskIntoConstraints = false
    memberBanner.addSubview(row)

    memberBannerHeightConstraint = memberBanner.heightAnchor.constraint(equalToConstant: 0)
    NSLayoutConstraint.activate([
      memberBanner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      memberBanner.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      memberBanner.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      memberBannerHeightConstraint,

      row.leadingAnchor.constraint(equalTo: memberBanner.leadingAnchor, constant: 16),
      row.trailingAnchor.constraint(equalTo: memberBanner.trailingAnchor, constant: -16),
      row.centerYAnchor.constraint(equalTo: memberBanner.centerYAnchor),
    ])
  }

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
    collectionView.accessibilityIdentifier = "today-outline-list"
    collectionView.register(TodayDayHeaderCell.self, forCellWithReuseIdentifier: TodayDayHeaderCell.reuseId)
    collectionView.register(TodayRowCell.self, forCellWithReuseIdentifier: TodayRowCell.reuseId)
    collectionView.register(TodayAppendAreaCell.self, forCellWithReuseIdentifier: TodayAppendAreaCell.reuseId)
    LodyScrollEdges.navigation(collectionView)
    view.addSubview(collectionView)

    NSLayoutConstraint.activate([
      collectionView.topAnchor.constraint(equalTo: memberBanner.bottomAnchor),
      collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    dataSource = UICollectionViewDiffableDataSource<String, Item>(collectionView: collectionView) { [weak self] cv, indexPath, item in
      guard let self else { return UICollectionViewCell() }
      switch item {
      case .dayHeader(let date):
        let cell = cv.dequeueReusableCell(withReuseIdentifier: TodayDayHeaderCell.reuseId, for: indexPath) as! TodayDayHeaderCell
        let syncState = self.store.pages[date]?.syncState ?? .idle
        cell.configure(date: date, syncState: syncState)
        cell.onTapDay = { [weak self] in self?.pushDayFocus(date: date) }
        return cell

      case .node(let date, let nodeId):
        let cell = cv.dequeueReusableCell(withReuseIdentifier: TodayRowCell.reuseId, for: indexPath) as! TodayRowCell
        guard let row = self.rowModel(date: date, nodeId: nodeId) else { return cell }
        let isEditing = self.editingTarget?.date == date && self.editingTarget?.nodeId == nodeId
        let isSelected = self.selectedDateForBatch == date && self.isNodeOrAncestorSelected(date: date, row: row)
        let isMulti = !self.selectedNodeIds.isEmpty
        let highlightDepth = self.dragHighlight?.date == date ? self.dragHighlight?.depth : nil
        cell.configure(
          date: date,
          row: row,
          source: self.store.source,
          sessionSnapshot: self.store.sessionSnapshot,
          memberName: { self.store.memberName(for: $0) },
          isEditing: isEditing,
          isBlockSelected: isSelected,
          isMultiSelecting: isMulti,
          highlightedGuideDepth: highlightDepth,
          availableWidth: cv.bounds.width,
          activeEditor: isEditing ? self.activeEditor : nil
        )
        cell.onTapLeading = { [weak self] in
          guard let self, let current = self.rowModel(date: date, nodeId: nodeId) else { return }
          self.handleLeadingTap(date: date, row: current)
        }
        cell.onTapTodo = { [weak self] in
          guard let self, let current = self.rowModel(date: date, nodeId: nodeId) else { return }
          self.handleTodoTap(date: date, row: current)
        }
        cell.onTapBrowseText = { [weak self] offset in
          guard let self, let current = self.rowModel(date: date, nodeId: nodeId) else { return }
          if !self.selectedNodeIds.isEmpty {
            self.toggleBatchSelection(date: date, nodeId: nodeId)
          } else {
            self.beginEditing(date: date, row: current, caretOffset: offset)
          }
        }
        cell.onTapBrowseSessionMention = { [weak self] sessionId, sourceView, _ in
          guard let self else { return }
          if !self.selectedNodeIds.isEmpty {
            self.toggleBatchSelection(date: date, nodeId: nodeId)
            return
          }
          self.presentSessionPopover(sessionId: sessionId, anchoredTo: sourceView)
        }
        cell.onTapBrowseMemberMention = { [weak self] userId in
          guard let self else { return }
          self.exitEditAndSelection()
          self.store.switchOwner(to: userId)
        }
        return cell

      case .appendArea(let date):
        let cell = cv.dequeueReusableCell(withReuseIdentifier: TodayAppendAreaCell.reuseId, for: indexPath) as! TodayAppendAreaCell
        let isEmpty = self.store.pages[date]?.visible.isEmpty ?? true
        let key = isEmpty ? "today.placeholder.addNote" : "today.placeholder.appendNote"
        cell.configure(placeholder: String(localized: String.LocalizationValue(key), bundle: .lody), identifier: "today-append-\(date)")
        cell.onTapAppend = { [weak self] in self?.appendLine(in: date) }
        return cell
      }
    }

    // Wire browse-mode long press disambiguation & same-day drag reorder (spec 6.2A).
    dragController.attach(to: collectionView, container: view)
    dragController.isEditingActive = { [weak self] in self?.editingTarget != nil }
    dragController.descriptorAt = { [weak self] indexPath in
      guard let self, let item = self.dataSource.itemIdentifier(for: indexPath),
            case .node(let date, let nodeId) = item,
            let row = self.rowModel(date: date, nodeId: nodeId) else { return nil }
      return TodayOutlineDragController.DragRowDescriptor(date: date, row: row, indexPath: indexPath)
    }
    dragController.dateAtPoint = { [weak self] point in
      guard let self, let indexPath = self.collectionView.indexPathForItem(at: point),
            let item = self.dataSource.itemIdentifier(for: indexPath) else { return nil }
      switch item {
      case .dayHeader(let d), .node(let d, _), .appendArea(let d): return d
      }
    }
    dragController.visibleRowsForDate = { [weak self] date in
      self?.store.pages[date]?.visible ?? []
    }
    dragController.frameForRow = { [weak self] date, nodeId in
      guard let self, let idx = self.dataSource.indexPath(for: .node(date: date, nodeId: nodeId)) else { return nil }
      return self.collectionView.layoutAttributesForItem(at: idx)?.frame
    }
    dragController.selectedBlockIds = { [weak self] in self?.selectedNodeIds ?? [] }
    dragController.onOpenNodeMenu = { [weak self] descriptor, sourceView in
      self?.presentNodeMenu(date: descriptor.date, row: descriptor.row, sourceView: sourceView)
    }
    dragController.onDragStateChanged = { [weak self] sourceDate, targetDate, depth in
      guard let self else { return }
      if self.draggingDate != sourceDate {
        if let previous = self.draggingDate, previous != self.selectedDateForBatch {
          self.store.pinDate(previous, pinned: false)
        }
        if let sourceDate { self.store.pinDate(sourceDate, pinned: true) }
        self.draggingDate = sourceDate
      }
      if let targetDate { self.dragHighlight = (targetDate, depth) }
      else { self.dragHighlight = nil }
      self.reconfigureVisibleRows()
    }
    dragController.onHoverFoldedParent = { [weak self] date, id in
      Task { _ = await self?.store.runCommand(date: date, command: .setCollapsed(.init(nodeId: id, collapsed: false))) }
    }
    dragController.onCommitMove = { [weak self] date, targetDate, ids, parentId, index in
      guard let self else { return }
      Task { @MainActor in
        if date == targetDate {
          _ = await self.store.runCommand(date: date, command: .moveTo(.init(ids: ids, parentId: parentId, index: index)))
        } else {
          await self.moveAcross(date: date, targetDate: targetDate, ids: ids, source: .drag, parentId: parentId, index: index)
        }
      }
    }
  }

  private func setupEditorAndOverlays() {
    activeEditor.source = store.source
    activeEditor.memberName = { [weak self] id in self?.store.memberName(for: id) }
    activeEditor.accessoryToolbar = keyboardToolbar

    activeEditor.onEditCommitted = { [weak self] nodeId, text, mentions, caret in
      guard let self, let target = self.editingTarget, target.nodeId == nodeId else { return }
      let wireMentions = mentions.map { RuntimeContract.TodayMention(start: $0.start, kind: $0.kind, id: $0.id) }
      Task { @MainActor in
        _ = await self.store.runCommand(
          date: target.date,
          command: .editText(.init(nodeId: nodeId, text: text, mentions: wireMentions, caretOffset: caret))
        )
      }
    }
    activeEditor.onSplit = { [weak self] nodeId, offset in
      guard let self, let target = self.editingTarget else { return }
      Task { @MainActor in
        _ = await self.store.runCommand(date: target.date, command: .split(.init(nodeId: nodeId, offset: offset)))
      }
    }
    activeEditor.onEnterOnEmpty = { [weak self] nodeId in
      guard let self, let target = self.editingTarget else { return }
      Task { @MainActor in
        _ = await self.store.runCommand(date: target.date, command: .enterOnEmpty(.init(nodeId: nodeId)))
      }
    }
    activeEditor.onMergeWithPrevious = { [weak self] nodeId in
      guard let self, let target = self.editingTarget else { return }
      Task { @MainActor in
        _ = await self.store.runCommand(date: target.date, command: .mergeWithPrevious(.init(nodeId: nodeId)))
      }
    }
    activeEditor.onIndent = { [weak self] in self?.runEditingStructural(.indent) }
    activeEditor.onOutdent = { [weak self] in self?.runEditingStructural(.outdent) }
    activeEditor.onCycleTodo = { [weak self] in self?.runEditingStructural(.cycleTodo) }
    activeEditor.onUndo = { [weak self] in self?.performUndo() }
    activeEditor.onRedo = { [weak self] in self?.performRedo() }
    activeEditor.onPasteText = { [weak self] nodeId, offset, pasted in
      guard let self, let target = self.editingTarget else { return }
      Task { @MainActor in
        _ = await self.store.runCommand(
          date: target.date,
          command: .pasteText(.init(positionKind: .text, nodeId: nodeId, offset: offset, text: pasted))
        )
      }
    }
    activeEditor.onSelectionMentionChanged = { [weak self] mention in
      guard let self else { return }
      let isSession = mention?.kind == "session"
      let canFold = self.editingTarget.flatMap { self.rowModel(date: $0.date, nodeId: $0.nodeId)?.hasChildren } ?? false
      self.keyboardToolbar.update(selectedSessionMention: isSession, canFold: canFold)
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
      guard let self, let target = self.editingTarget else { return }
      self.heightCache.removeValue(forKey: "\(target.date):\(target.nodeId)")
      UIView.performWithoutAnimation {
        self.collectionView.collectionViewLayout.invalidateLayout()
      }
    }
    activeEditor.onEndEditing = { [weak self] in
      guard let self else { return }
      self.finishEditing()
    }

    keyboardToolbar.onAction = { [weak self] action in
      self?.handleToolbarAction(action)
    }

    mentionBar.translatesAutoresizingMaskIntoConstraints = false
    mentionBar.onSelect = { [weak self] kind, id in
      self?.insertSelectedMention(kind: kind, id: id)
    }
    view.addSubview(mentionBar)

    batchBar.translatesAutoresizingMaskIntoConstraints = false
    batchBar.onAction = { [weak self] action in
      self?.handleBatchAction(action)
    }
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

  private func setupBackToTodayPill() {
    var config = UIButton.Configuration.filled()
    config.title = String(localized: "today.action.backToToday", bundle: .lody)
    config.image = UIImage(systemName: "arrow.uturn.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
    config.imagePadding = 6
    config.cornerStyle = .capsule
    config.baseBackgroundColor = TodayPalette.accent
    config.baseForegroundColor = TodayPalette.onAccent
    config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
    backToTodayButton.configuration = config
    backToTodayButton.isHidden = true
    backToTodayButton.accessibilityIdentifier = "today-back-to-today"
    backToTodayButton.layer.shadowColor = UIColor.black.cgColor
    backToTodayButton.layer.shadowOpacity = 0.16
    backToTodayButton.layer.shadowRadius = 8
    backToTodayButton.layer.shadowOffset = CGSize(width: 0, height: 3)
    backToTodayButton.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.exitEditAndSelection()
      self.store.backToToday()
      self.collectionView.setContentOffset(.zero, animated: true)
    }, for: .touchUpInside)
    backToTodayButton.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(backToTodayButton)

    NSLayoutConstraint.activate([
      backToTodayButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      backToTodayButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
      backToTodayButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
  }

  private func wireStore() {
    store.onChange = { [weak self] change in
      self?.handleStoreChange(change)
    }
    store.onFocusIntent = { [weak self] date, intent in
      self?.applyFocusIntent(date: date, intent: intent)
    }
    store.onDayRollover = { [weak self] _ in
      guard let self else { return }
      // Spec: cross-midnight prepends new Today at top without jumping current scroll position.
      self.handleStoreChange(.structure)
    }
  }

  // MARK: - Rendering

  private func handleStoreChange(_ change: TodayStore.Change) {
    guard isViewLoaded else { return }
    updateLockState()
    guard store.isPlaintext else { return }

    // Defer expensive layout/diffing while the Today tab is off-screen (e.g. Chats tab is active).
    guard isViewVisible || view.window != nil else {
      pendingChange.merge(change)
      return
    }

    if change.sessionsChanged, !change.structureChanged, change.changedDates.isEmpty {
      updateNavigationItems()
      reconfigureVisibleRows(onlyWithMentions: true)
      if hasLoadedMentionRows() {
        collectionView.collectionViewLayout.invalidateLayout()
      }
      return
    }

    render(change: change)
  }

  private func hasLoadedMentionRows() -> Bool {
    for date in store.streamDates {
      if store.pages[date]?.visible.contains(where: { !$0.mentions.isEmpty }) == true {
        return true
      }
    }
    return false
  }

  private func render(change: TodayStore.Change = .structure) {
    guard isViewLoaded else { return }
    updateLockState()
    guard store.isPlaintext else { return }

    let showOtherBanner = store.isViewingOtherMember
    memberBannerHeightConstraint.constant = showOtherBanner ? 44 : 0
    if showOtherBanner {
      memberBannerLabel.text = String.localizedStringWithFormat(
        String(localized: "today.member.viewingBanner", bundle: .lody),
        store.ownerDisplayName()
      )
    }

    backToTodayButton.isHidden = store.isAnchoredAtToday || editingTarget != nil || !selectedNodeIds.isEmpty
    updateNavigationItems()
    let targetDates: Set<String>? = change.structureChanged || change.sessionsChanged ? nil : change.changedDates
    applySnapshot(animating: false, changedDates: targetDates)
  }

  private func updateLockState() {
    if store.isPlaintext {
      lockOverlay?.removeFromSuperview()
      lockOverlay = nil
      collectionView.isHidden = false
      return
    }
    collectionView.isHidden = true
    backToTodayButton.isHidden = true
    memberBannerHeightConstraint.constant = 0
    guard lockOverlay == nil else { return }
    var config = LodyEmptyConfiguration()
    config.image = UIImage(systemName: "lock.shield")
    config.text = String(localized: "today.e2ee.title", bundle: .lody)
    config.secondaryText = String(localized: "today.e2ee.message", bundle: .lody)
    let stateView = LodyEmptyStateView(configuration: config)
    stateView.translatesAutoresizingMaskIntoConstraints = false
    stateView.accessibilityIdentifier = "today-e2ee-lock"
    view.addSubview(stateView)
    NSLayoutConstraint.activate([
      stateView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      stateView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      stateView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      stateView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    lockOverlay = stateView
  }

  private func applySnapshot(animating: Bool, changedDates: Set<String>?) {
    var snapshot = NSDiffableDataSourceSnapshot<String, Item>()
    for date in store.streamDates {
      snapshot.appendSections([date])
      var items: [Item] = [.dayHeader(date)]
      let rows = store.pages[date]?.visible ?? []
      items.append(contentsOf: rows.map { .node(date: date, nodeId: $0.id) })
      if date == store.anchorDate {
        items.append(.appendArea(date))
      }
      snapshot.appendItems(items, toSection: date)
    }
    if heightCache.count > 1024 {
      let activeDates = Set(store.streamDates)
      heightCache = heightCache.filter { key, _ in
        guard let sep = key.firstIndex(of: ":") else { return false }
        return activeDates.contains(String(key[..<sep]))
      }
    }
    dataSource.apply(snapshot, animatingDifferences: animating) { [weak self] in
      guard let self else { return }
      self.reconfigureVisibleRows(onlyDates: changedDates)
      self.syncVisibleWindow()
    }
  }

  private func reconfigureVisibleRows(onlyDates: Set<String>? = nil, onlyWithMentions: Bool = false) {
    let sessionSnapshot = store.sessionSnapshot
    for cell in collectionView.visibleCells {
      guard let indexPath = collectionView.indexPath(for: cell),
            let item = dataSource.itemIdentifier(for: indexPath) else { continue }
      if let headerCell = cell as? TodayDayHeaderCell, case .dayHeader(let date) = item {
        if onlyWithMentions { continue }
        if let onlyDates, !onlyDates.contains(date) { continue }
        let syncState = store.pages[date]?.syncState ?? .idle
        headerCell.configure(date: date, syncState: syncState)
        continue
      }
      guard let rowCell = cell as? TodayRowCell,
            case .node(let date, let nodeId) = item,
            let row = rowModel(date: date, nodeId: nodeId) else { continue }
      if let onlyDates, !onlyDates.contains(date) { continue }
      if onlyWithMentions, row.mentions.isEmpty { continue }
      let isEditing = editingTarget?.date == date && editingTarget?.nodeId == nodeId
      let isSelected = selectedDateForBatch == date && isNodeOrAncestorSelected(date: date, row: row)
      let highlightDepth = dragHighlight?.date == date ? dragHighlight?.depth : nil
      rowCell.configure(
        date: date,
        row: row,
        source: store.source,
        sessionSnapshot: sessionSnapshot,
        memberName: { self.store.memberName(for: $0) },
        isEditing: isEditing,
        isBlockSelected: isSelected,
        isMultiSelecting: !selectedNodeIds.isEmpty,
        highlightedGuideDepth: highlightDepth,
        availableWidth: collectionView.bounds.width,
        activeEditor: isEditing ? activeEditor : nil
      )
    }
  }

  private func enclosingPageNavigationItem() -> UINavigationItem {
    var cursor = parent
    while let current = cursor {
      if let page = current as? LodyPageController { return page.navigationItem }
      cursor = current.parent
    }
    return navigationItem
  }

  private func updateNavigationItems() {
    let navItem = enclosingPageNavigationItem()
    navItem.title = String(localized: "today.title", bundle: .lody)

    guard store.isPlaintext else {
      navItem.rightBarButtonItems = nil
      return
    }

    // Spec 5A: Edit mode replaces trailing nav items with [Undo] [Redo] [Done].
    if let historyDate = editingTarget?.date ?? selectedDateForBatch {
      let page = store.pages[historyDate]
      let done = UIBarButtonItem(
        title: String(localized: "common.done", bundle: .lody),
        style: .plain,
        target: self,
        action: #selector(tapDoneEditing)
      )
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
      let redo = UIBarButtonItem(
        image: UIImage(systemName: "arrow.uturn.forward"),
        style: .plain,
        target: self,
        action: #selector(tapRedo)
      )
      redo.isEnabled = page?.canRedo ?? false
      redo.accessibilityIdentifier = "today-nav-redo"
      redo.accessibilityLabel = String(localized: "today.action.redo", bundle: .lody)
      let undo = UIBarButtonItem(
        image: UIImage(systemName: "arrow.uturn.backward"),
        style: .plain,
        target: self,
        action: #selector(tapUndo)
      )
      undo.isEnabled = page?.canUndo ?? false
      undo.accessibilityIdentifier = "today-nav-undo"
      undo.accessibilityLabel = String(localized: "today.action.undo", bundle: .lody)
      navItem.rightBarButtonItems = editingTarget == nil ? [redo, undo] : [done, redo, undo]
      return
    }

    let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: buildMoreMenu())
    more.accessibilityIdentifier = "today-nav-more"
    more.accessibilityLabel = String(localized: "common.more", bundle: .lody)

    let calendar = UIBarButtonItem(
      image: UIImage(systemName: "calendar"),
      primaryAction: UIAction { [weak self] _ in self?.presentCalendar() }
    )
    calendar.accessibilityIdentifier = "today-nav-calendar"
    calendar.accessibilityLabel = String(localized: "today.calendar.title", bundle: .lody)

    if let pinState, pinState.available {
      let pin = TodayPinBarButton.make(pinned: pinState.isPinned) { [weak self] in
        self?.exitEditAndSelection()
        self?.pinState?.onToggle()
      }
      navItem.rightBarButtonItems = [more, pin, calendar]
    } else {
      navItem.rightBarButtonItems = [more, calendar]
    }
  }

  func scrollToTop(animated: Bool = true) {
    guard isViewLoaded, collectionView != nil else { return }
    let topOffset = CGPoint(x: 0, y: -collectionView.adjustedContentInset.top)
    collectionView.setContentOffset(topOffset, animated: animated && !UIAccessibility.isReduceMotionEnabled)
  }

  private func buildMoreMenu() -> UIMenu {
    var actions: [UIMenuElement] = []
    if store.pages[store.anchorDate]?.canUndo == true {
      actions.append(UIAction(title: String(localized: "today.action.undo", bundle: .lody), image: UIImage(systemName: "arrow.uturn.backward")) { [weak self] _ in self?.performUndo() })
    }
    if store.pages[store.anchorDate]?.canRedo == true {
      actions.append(UIAction(title: String(localized: "today.action.redo", bundle: .lody), image: UIImage(systemName: "arrow.uturn.forward")) { [weak self] _ in self?.performRedo() })
    }
    let members = store.orderedMembers()
    if members.count > 1 {
      actions.append(UIAction(
        title: String(localized: "today.menu.viewMember", bundle: .lody),
        image: UIImage(systemName: "person.2")
      ) { [weak self] _ in self?.presentMemberPicker() })
    }
    actions.append(UIAction(
      title: String(localized: "today.action.copyLink", bundle: .lody),
      image: UIImage(systemName: "link")
    ) { [weak self] _ in
      guard let self else { return }
      UIPasteboard.general.string = TodayDateHelper.buildLink(
        workspaceId: self.store.workspaceId,
        userId: self.store.ownerUserId,
        date: self.store.anchorDate
      )
      LodyToastOverlay.shared.show(message: String(localized: "today.toast.linkCopied", bundle: .lody), kind: .neutral)
    })
    actions.append(UIAction(
      title: String(localized: "today.action.copyMarkdown", bundle: .lody),
      image: UIImage(systemName: "doc.on.doc")
    ) { [weak self] _ in self?.copyDayMarkdown(date: self?.store.anchorDate ?? TodayDateHelper.localToday()) })
    return UIMenu(children: actions)
  }

  // MARK: - Editing & Focus

  private func beginEditing(date: String, row: TodayNodeRow, caretOffset: Int?, toEnd: Bool = false) {
    exitBatchSelection()
    if let prev = editingTarget?.date, prev != date {
      store.pinDate(prev, pinned: false)
    }
    editingTarget = (date, row.id)
    store.pinDate(date, pinned: true)
    let textWidth = TodayRowCell.textWidth(forCellWidth: collectionView.bounds.width, depth: row.depth, hasTodo: row.todo != nil)
    activeEditor.mount(date: date, row: row, maxWidth: textWidth, caretOffset: caretOffset, toEnd: toEnd, becomeFirstResponder: true)
    keyboardToolbar.update(selectedSessionMention: false, canFold: row.hasChildren, canFocus: true)
    reconfigureVisibleRows()
    updateNavigationItems()
    backToTodayButton.isHidden = true
    if let indexPath = dataSource.indexPath(for: .node(date: date, nodeId: row.id)) {
      collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: true)
    }
  }

  private func finishEditing() {
    guard let prev = editingTarget else { return }
    activeEditor.flushPendingEditNow()
    editingTarget = nil
    store.pinDate(prev.date, pinned: false)
    pendingMentionRange = nil
    mentionBar.isHidden = true
    activeEditor.removeFromSuperview()
    reconfigureVisibleRows()
    updateNavigationItems()
    backToTodayButton.isHidden = store.isAnchoredAtToday || !selectedNodeIds.isEmpty
  }

  func exitEditAndSelection() {
    activeEditor.resignFocus()
    finishEditing()
    exitBatchSelection()
  }

  private func applyFocusIntent(date: String, intent: TodayFocusTarget) {
    switch intent {
    case .caret(let nodeId, let offset, let toEnd):
      guard let row = rowModel(date: date, nodeId: nodeId) else { return }
      beginEditing(date: date, row: row, caretOffset: offset, toEnd: toEnd)
    case .blockSelect(let nodeIds):
      guard !selectedNodeIds.isEmpty else { return }
      selectMovedBlocks(date: date, nodeIds: nodeIds)
    }
  }

  func selectMovedBlocks(date: String, nodeIds: [String]) {
    if !store.streamDates.contains(date) { store.jumpToDate(date) }
    enterBatchSelection(date: date, nodeIds: nodeIds)
    if let id = nodeIds.first, let index = dataSource.indexPath(for: .node(date: date, nodeId: id)) {
      collectionView.scrollToItem(at: index, at: .centeredVertically, animated: true)
    }
  }

  private func appendLine(in date: String) {
    exitBatchSelection()
    Task { @MainActor [weak self] in
      guard let self else { return }
      _ = await self.store.runCommand(date: date, command: .insertFirst(.init(text: "")))
    }
  }

  private func handleLeadingTap(date: String, row: TodayNodeRow) {
    if !selectedNodeIds.isEmpty {
      toggleBatchSelection(date: date, nodeId: row.id)
      return
    }
    if row.hasChildren {
      toggleFold(date: date, row: row)
      return
    }
    // Leaf (`•`): tapping directly pushes Focus view for this node (both regular and todo leaves).
    exitEditAndSelection()
    pushNodeFocus(date: date, rootId: row.id)
  }

  private func handleTodoTap(date: String, row: TodayNodeRow) {
    if !selectedNodeIds.isEmpty {
      toggleBatchSelection(date: date, nodeId: row.id)
      return
    }
    guard let todo = row.todo else { return }
    let nextState: RuntimeContract.TodayCommandSetTodoState = todo == .done ? .todo : .done
    Task { @MainActor [weak self] in
      _ = await self?.store.runCommand(date: date, command: .setTodo(.init(ids: [row.id], state: nextState)))
    }
  }

  private func toggleFold(date: String, row: TodayNodeRow) {
    guard row.hasChildren else { return }
    Task { @MainActor [weak self] in
      _ = await self?.store.runCommand(date: date, command: .setCollapsed(.init(nodeId: row.id, collapsed: !row.collapsed)))
    }
  }

  private func pushDayFocus(date: String) {
    exitEditAndSelection()
    let focus = TodayFocusController(store: store, date: date, rootNodeId: nil)
    LodyShell.shared.pushNative(focus, title: TodayDateHelper.displayTitle(for: date), from: self)
  }

  private func pushNodeFocus(date: String, rootId: String) {
    let focus = TodayFocusController(store: store, date: date, rootNodeId: rootId)
    LodyShell.shared.pushNative(focus, title: "", from: self)
  }

  // MARK: - Toolbar & Mentions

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
      guard let target = editingTarget else { return }
      exitEditAndSelection()
      pushNodeFocus(date: target.date, rootId: target.nodeId)
    case .toggleFold:
      guard let target = editingTarget, let row = rowModel(date: target.date, nodeId: target.nodeId), row.hasChildren else { return }
      toggleFold(date: target.date, row: row)
    case .convertToTask:
      guard let target = editingTarget, let row = rowModel(date: target.date, nodeId: target.nodeId) else { return }
      activeEditor.flushPendingEditNow()
      activeEditor.resignFocus()
      presentConvertToTask(date: target.date, row: row)
    case .multiSelect:
      guard let target = editingTarget else { return }
      activeEditor.resignFocus()
      enterBatchSelection(date: target.date, nodeIds: [target.nodeId])
    case .nodeMenu:
      guard let target = editingTarget, let row = rowModel(date: target.date, nodeId: target.nodeId) else { return }
      activeEditor.flushPendingEditNow()
      presentNodeMenu(date: target.date, row: row, sourceView: activeEditor)
    case .dismissKeyboard:
      activeEditor.resignFocus()
    }
  }

  private enum StructuralShortcut { case indent, outdent, cycleTodo, moveUp, moveDown }

  private func runEditingStructural(_ shortcut: StructuralShortcut) {
    guard let target = editingTarget else { return }
    activeEditor.flushPendingEditNow()
    let ids = [target.nodeId]
    let command: RuntimeContract.TodayCommand
    switch shortcut {
    case .indent: command = .indent(.init(ids: ids))
    case .outdent: command = .outdent(.init(ids: ids))
    case .cycleTodo: command = .cycleTodo(.init(ids: ids))
    case .moveUp: command = .moveUp(.init(ids: ids))
    case .moveDown: command = .moveDown(.init(ids: ids))
    }
    Task { @MainActor [weak self] in
      _ = await self?.store.runCommand(date: target.date, command: command)
    }
  }

  private func insertSelectedMention(kind: String, id: String) {
    guard let target = editingTarget else { return }
    let replace = pendingMentionRange ?? NSRange(location: activeEditor.currentCaretOffset, length: 0)
    pendingMentionRange = nil
    mentionBar.isHidden = true
    activeEditor.flushPendingEditNow()
    Task { @MainActor [weak self] in
      _ = await self?.store.runCommand(
        date: target.date,
        command: .insertMention(.init(
          nodeId: target.nodeId,
          offset: replace.location,
          deleteCount: replace.length,
          kind: kind,
          id: id
        ))
      )
    }
  }

  @objc private func tapUndo() { performUndo() }
  @objc private func tapRedo() { performRedo() }
  @objc private func tapDoneEditing() { activeEditor.resignFocus() }

  private func performUndo() {
    guard let date = editingTarget?.date ?? selectedDateForBatch ?? store.streamDates.first else { return }
    activeEditor.flushPendingEditNow()
    Task { @MainActor [weak self] in
      _ = await self?.store.runCommand(date: date, command: .undo(.init()))
    }
  }

  private func performRedo() {
    guard let date = editingTarget?.date ?? selectedDateForBatch ?? store.streamDates.first else { return }
    activeEditor.flushPendingEditNow()
    Task { @MainActor [weak self] in
      _ = await self?.store.runCommand(date: date, command: .redo(.init()))
    }
  }

  // MARK: - Batch Selection & Node Menu

  private func enterBatchSelection(date: String, nodeIds: [String]) {
    activeEditor.resignFocus()
    finishEditing()
    if let prev = selectedDateForBatch, prev != date {
      store.pinDate(prev, pinned: false)
    }
    selectedDateForBatch = date
    selectedNodeIds = nodeIds
    store.pinDate(date, pinned: true)
    batchBar.update(selectedCount: selectedNodeIds.count, canMoveToToday: date != store.localToday)
    backToTodayButton.isHidden = true
    updateNavigationItems()
    reconfigureVisibleRows()
  }

  private func toggleBatchSelection(date: String, nodeId: String) {
    if selectedDateForBatch != date {
      enterBatchSelection(date: date, nodeIds: [nodeId])
      return
    }
    if let idx = selectedNodeIds.firstIndex(of: nodeId) {
      selectedNodeIds.remove(at: idx)
    } else {
      selectedNodeIds.append(nodeId)
    }
    if selectedNodeIds.isEmpty {
      exitBatchSelection()
    } else {
      batchBar.update(selectedCount: selectedNodeIds.count, canMoveToToday: date != store.localToday)
      reconfigureVisibleRows()
    }
  }

  private func exitBatchSelection() {
    if let prev = selectedDateForBatch {
      store.pinDate(prev, pinned: false)
    }
    selectedDateForBatch = nil
    selectedNodeIds = []
    batchBar.update(selectedCount: 0)
    backToTodayButton.isHidden = store.isAnchoredAtToday || editingTarget != nil
    updateNavigationItems()
    reconfigureVisibleRows()
  }

  private func isNodeOrAncestorSelected(date: String, row: TodayNodeRow) -> Bool {
    guard !selectedNodeIds.isEmpty else { return false }
    if selectedNodeIds.contains(row.id) { return true }
    var parentId = row.parentId
    while let pid = parentId {
      if selectedNodeIds.contains(pid) { return true }
      parentId = store.row(date: date, nodeId: pid)?.parentId
    }
    return false
  }

  private func handleBatchAction(_ action: TodayBatchBar.Action) {
    guard let date = selectedDateForBatch, !selectedNodeIds.isEmpty else {
      exitBatchSelection()
      return
    }
    let ids = selectedNodeIds
    switch action {
    case .done:
      exitBatchSelection()
    case .cycleTodo:
      Task { _ = await store.runCommand(date: date, command: .cycleTodo(.init(ids: ids))) }
    case .indent:
      Task { _ = await store.runCommand(date: date, command: .indent(.init(ids: ids))) }
    case .outdent:
      Task { _ = await store.runCommand(date: date, command: .outdent(.init(ids: ids))) }
    case .moveUp:
      Task { _ = await store.runCommand(date: date, command: .moveUp(.init(ids: ids))) }
    case .moveDown:
      Task { _ = await store.runCommand(date: date, command: .moveDown(.init(ids: ids))) }
    case .moveToToday:
      Task { await moveAcross(date: date, targetDate: store.localToday, ids: ids, source: .batchBar) }
    case .convertToTask:
      guard ids.count == 1, let row = rowModel(date: date, nodeId: ids[0]) else { return }
      exitBatchSelection()
      presentConvertToTask(date: date, row: row)
    case .copy:
      Task { @MainActor [weak self] in
        guard let self, let extracted = await self.store.extract(date: date, ids: ids) else { return }
        UIPasteboard.general.string = extracted.markdown
        LodyToastOverlay.shared.show(message: String(localized: "today.toast.copied", bundle: .lody), kind: .neutral)
        self.exitBatchSelection()
      }
    case .delete:
      Task { @MainActor [weak self] in
        guard let self else { return }
        _ = await self.store.runCommand(date: date, command: .deleteNodes(.init(ids: ids)))
        self.exitBatchSelection()
      }
    }
  }

  private enum MoveSource { case drag, nodeSheet, batchBar }

  private func moveAcross(date: String, targetDate: String, ids: [String], source: MoveSource, parentId: String? = nil, index: Int? = nil) async {
    guard let destination = await store.moveAcross(date: date, targetDate: targetDate, ids: ids, parentId: parentId, index: index) else {
      LodyToastOverlay.shared.show(message: String(localized: "today.drag.crossDayDenied", bundle: .lody), kind: .warning)
      return
    }
    switch source {
    case .drag:
      exitBatchSelection()
    case .nodeSheet:
      exitBatchSelection()
      LodyToastOverlay.shared.show(message: String(localized: "today.toast.movedToToday", bundle: .lody), kind: .neutral)
    case .batchBar:
      if !selectedNodeIds.isEmpty, case .blockSelect(let nodeIds)? = destination.focusIntent {
        selectMovedBlocks(date: destination.date, nodeIds: nodeIds)
      }
    }
  }

  private func presentNodeMenu(date: String, row: TodayNodeRow, sourceView: UIView) {
    let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
    sheet.addAction(UIAlertAction(title: String(localized: "today.action.focusNode", bundle: .lody), style: .default) { [weak self] _ in
      self?.exitEditAndSelection()
      self?.pushNodeFocus(date: date, rootId: row.id)
    })
    sheet.addAction(UIAlertAction(title: String(localized: "today.toolbar.todo", bundle: .lody), style: .default) { [weak self] _ in
      Task { _ = await self?.store.runCommand(date: date, command: .cycleTodo(.init(ids: [row.id]))) }
    })
    sheet.addAction(UIAlertAction(title: String(localized: "today.action.convertToTask", bundle: .lody), style: .default) { [weak self] _ in
      self?.presentConvertToTask(date: date, row: row)
    })
    if date != store.localToday {
      sheet.addAction(UIAlertAction(title: String(localized: "today.action.moveToToday", bundle: .lody), style: .default) { [weak self] _ in
        guard let self else { return }
        Task { await self.moveAcross(date: date, targetDate: self.store.localToday, ids: [row.id], source: .nodeSheet) }
      })
    }
    sheet.addAction(UIAlertAction(title: String(localized: "today.action.multiSelect", bundle: .lody), style: .default) { [weak self] _ in
      self?.enterBatchSelection(date: date, nodeIds: [row.id])
    })
    sheet.addAction(UIAlertAction(title: String(localized: "today.action.copy", bundle: .lody), style: .default) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, let extracted = await self.store.extract(date: date, ids: [row.id]) else { return }
        UIPasteboard.general.string = extracted.markdown
        LodyToastOverlay.shared.show(message: String(localized: "today.toast.copied", bundle: .lody), kind: .neutral)
      }
    })
    sheet.addAction(UIAlertAction(title: String(localized: "today.action.delete", bundle: .lody), style: .destructive) { [weak self] _ in
      Task { _ = await self?.store.runCommand(date: date, command: .deleteNodes(.init(ids: [row.id]))) }
    })
    sheet.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    if let pop = sheet.popoverPresentationController {
      pop.sourceView = sourceView
      pop.sourceRect = sourceView.bounds
    }
    present(sheet, animated: true)
  }

  // MARK: - Popover, Sheets, Convert to Task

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

  private var isHostedInPinnedColumn: Bool {
    if pinState?.isPinned == true { return true }
    return HomeController.current?.isPinnedTodayNavigation(navigationController) == true
  }

  private func openConversation(sessionId: String) {
    let state = store.source.state
    guard state.catalog.session(sessionId) != nil else {
      LodyToastOverlay.shared.show(message: String(localized: "today.mention.sessionMissing", bundle: .lody), kind: .error)
      return
    }
    if isHostedInPinnedColumn, let home = HomeController.current {
      exitEditAndSelection()
      home.openSession(sessionId)
      return
    }
    // Spec 6.1A: Session detail pushes onto the SAME linear navigation stack (Home -> Today -> Focus -> Session).
    let sessionVC = SessionController(sessionId: sessionId, source: store.source)
    LodyShell.shared.pushNative(sessionVC, title: "", from: self)
  }

  private func presentCalendar() {
    exitEditAndSelection()
    TodayCalendarPresenter.present(
      selectedDate: store.anchorDate,
      registeredDates: store.registeredDates,
      from: self
    ) { [weak self] date in
      self?.store.jumpToDate(date)
    }
  }

  private func presentMemberPicker() {
    exitEditAndSelection()
    TodayMemberSheetPresenter.present(
      members: store.orderedMembers(),
      selectedUserId: store.ownerUserId,
      accountUserId: store.accountUserId,
      from: self
    ) { [weak self] nextUserId in
      self?.store.switchOwner(to: nextUserId)
    }
  }

  private func copyDayMarkdown(date: String) {
    let topIds = (store.pages[date]?.visible ?? []).filter { $0.depth == 0 }.map(\.id)
    guard !topIds.isEmpty else { return }
    Task { @MainActor [weak self] in
      guard let self, let extracted = await self.store.extract(date: date, ids: topIds) else { return }
      UIPasteboard.general.string = extracted.markdown
      LodyToastOverlay.shared.show(message: String(localized: "today.toast.copied", bundle: .lody), kind: .neutral)
    }
  }

  private func presentConvertToTask(date: String, row: TodayNodeRow) {
    guard store.isPlaintext else {
      LodyToastOverlay.shared.show(message: String(localized: "today.e2ee.blockedToast", bundle: .lody), kind: .warning)
      return
    }
    let expectedText = row.text
    let expectedMentions = row.mentions.map { RuntimeContract.TodayMention(start: $0.start, kind: $0.kind, id: $0.id) }
    Task { @MainActor [weak self] in
      guard let self, let extracted = await self.store.extract(date: date, ids: [row.id], includeAncestors: true) else { return }
      let state = self.store.source.state
      var params = CreateSessionHostParams()
      params.userId = state.userId
      params.workspaceId = state.workspaceId
      params.projects = InboxSections.sortProjects(state.catalog.projects, sessions: state.catalog.sessions, sort: .activity)
        .filter { !SessionRows.isChat($0.id) }
        .map { CreateProject(id: $0.id, machineId: $0.machineId, name: $0.name, rootPath: $0.rootPath) }
      params.machineNames = state.catalog.machineNames
      params.machineOs = state.catalog.machineOs
      let breadcrumb = "\(String(localized: "today.title", bundle: .lody)) \u{203A} \(date)"
      let sheet = TodayConvertTaskController(
        breadcrumbText: breadcrumb,
        plainPrompt: extracted.markdown,
        promptWithAncestors: extracted.markdownWithAncestors,
        hostParams: params
      ) { [weak self] sessionId in
        guard let self else { return }
        _ = await self.store.runCommand(
          date: date,
          command: .convertToMention(.init(
            nodeId: row.id,
            kind: "session",
            id: sessionId,
            expectedText: expectedText,
            expectedMentions: expectedMentions
          ))
        )
        if self.isHostedInPinnedColumn {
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

  // MARK: - Helpers & CollectionView Layout

  private func rowModel(date: String, nodeId: String) -> TodayNodeRow? {
    store.row(date: date, nodeId: nodeId)
  }

  private func syncVisibleWindow() {
    let visibleDates = Set(collectionView.indexPathsForVisibleItems.compactMap { path -> String? in
      guard let item = dataSource.itemIdentifier(for: path) else { return nil }
      switch item {
      case .dayHeader(let d), .node(let d, _), .appendArea(let d): return d
      }
    })
    store.updateVisibleWindow(visibleDates: visibleDates)
  }

  func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
    let width = max(1, collectionView.bounds.width)
    guard let item = dataSource.itemIdentifier(for: indexPath) else {
      return CGSize(width: width, height: TodayIndentMetrics.singleLineRowHeight)
    }
    switch item {
    case .dayHeader:
      return CGSize(width: width, height: 70)
    case .appendArea:
      return CGSize(width: width, height: 48)
    case .node(let date, let nodeId):
      let cacheKey = "\(date):\(nodeId)"
      if editingTarget?.date == date && editingTarget?.nodeId == nodeId {
        let row = rowModel(date: date, nodeId: nodeId)
        let textWidth = TodayRowCell.textWidth(
          forCellWidth: width,
          depth: row?.depth ?? 0,
          hasTodo: row?.todo != nil
        )
        return CGSize(
          width: width,
          height: max(TodayIndentMetrics.singleLineRowHeight, activeEditor.measuredHeight(forWidth: textWidth) + TodayIndentMetrics.rowVerticalPadding * 2)
        )
      }
      guard let row = rowModel(date: date, nodeId: nodeId) else {
        return CGSize(width: width, height: TodayIndentMetrics.singleLineRowHeight)
      }
      let hasTodo = row.todo != nil
      let sessionVersion = row.mentions.isEmpty ? 0 : store.sessionSnapshotVersion
      if let cached = heightCache[cacheKey],
         cached.text == row.text,
         cached.mentions == row.mentions,
         cached.depth == row.depth,
         cached.hasTodo == hasTodo,
         cached.sessionVersion == sessionVersion {
        return CGSize(width: width, height: cached.height)
      }
      let measured = TodayRowCell.measureHeight(
        row: row,
        cellWidth: width,
        source: store.source,
        sessionSnapshot: store.sessionSnapshot,
        memberName: { self.store.memberName(for: $0) },
        traits: traitCollection
      )
      heightCache[cacheKey] = HeightCacheEntry(
        text: row.text,
        mentions: row.mentions,
        depth: row.depth,
        hasTodo: hasTodo,
        sessionVersion: sessionVersion,
        height: measured
      )
      return CGSize(width: width, height: measured)
    }
  }

  func scrollViewDidScroll(_ scrollView: UIScrollView) {
    syncVisibleWindow()
  }
}
