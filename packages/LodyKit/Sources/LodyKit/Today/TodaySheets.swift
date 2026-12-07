import LodyCore
import LodyDesignSystem
import SwiftUI
import UIKit

// MARK: - Calendar half-sheet (Yesterday / Today / Tomorrow + registered date dots)

@MainActor
enum TodayCalendarPresenter {
  static func present(
    selectedDate: String,
    registeredDates: Set<String>,
    from controller: UIViewController,
    onSelect: @escaping (String) -> Void
  ) {
    let localToday = TodayDateHelper.localToday()
    let view = TodayCalendarSheetView(
      selectedDate: selectedDate,
      localToday: localToday,
      registeredDates: registeredDates
    ) { picked in
      controller.dismiss(animated: true) {
        onSelect(picked)
      }
    } onDismiss: {
      controller.dismiss(animated: true)
    }
    let host = UIHostingController(rootView: view)
    host.view.backgroundColor = TodayPalette.elevatedSurface
    if let sheet = host.sheetPresentationController {
      sheet.detents = [.medium(), .large()]
      sheet.prefersGrabberVisible = true
    }
    controller.present(host, animated: true)
  }
}

private struct TodayCalendarSheetView: View {
  let selectedDate: String
  let localToday: String
  let registeredDates: Set<String>
  let onPick: (String) -> Void
  let onDismiss: () -> Void

  @State private var displayedMonth: Date

  init(
    selectedDate: String,
    localToday: String,
    registeredDates: Set<String>,
    onPick: @escaping (String) -> Void,
    onDismiss: @escaping () -> Void
  ) {
    self.selectedDate = selectedDate
    self.localToday = localToday
    self.registeredDates = registeredDates
    self.onPick = onPick
    self.onDismiss = onDismiss
    let initial = TodayDateHelper.parse(selectedDate) ?? Date()
    _displayedMonth = State(initialValue: initial)
  }

  private let calendar = Calendar.current
  private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: LodySpacing.md) {
        HStack {
          Text(String(localized: "today.calendar.title", bundle: .lody))
            .lodyTextStyle(.headline)
            .foregroundStyle(TodayPalette.labelColor)
          Spacer()
          Button(String(localized: "common.cancel", bundle: .lody), action: onDismiss)
        }

        // Quick jump pills: Yesterday / Today / Tomorrow
        HStack(spacing: 8) {
          quickPill("today.date.yesterday", date: TodayDateHelper.offset(localToday, days: -1) ?? localToday, id: "today-cal-yesterday")
          quickPill("today.date.today", date: localToday, id: "today-cal-today")
          quickPill("today.date.tomorrow", date: TodayDateHelper.offset(localToday, days: 1) ?? localToday, id: "today-cal-tomorrow")
        }

        // Month navigation
        HStack {
          Button { shiftMonth(-1) } label: {
            Image(systemName: "chevron.left")
              .frame(width: 44, height: 44)
          }
          .accessibilityIdentifier("today-cal-prev")
          Spacer()
          Text(displayedMonth.formatted(.dateTime.year().month(.wide)))
            .lodyTextStyle(.headline)
            .foregroundStyle(TodayPalette.labelColor)
          Spacer()
          Button { shiftMonth(1) } label: {
            Image(systemName: "chevron.right")
              .frame(width: 44, height: 44)
          }
          .accessibilityIdentifier("today-cal-next")
        }

        // Weekday headers
        LazyVGrid(columns: columns, spacing: 6) {
          ForEach(Array(calendar.veryShortWeekdaySymbols.enumerated()), id: \.offset) { _, symbol in
            Text(symbol)
              .lodyTextStyle(.caption)
              .foregroundStyle(TodayPalette.tertiaryLabelColor)
              .frame(maxWidth: .infinity)
          }
        }

        // Day cells
        LazyVGrid(columns: columns, spacing: 6) {
          ForEach(Array(monthCells().enumerated()), id: \.offset) { _, cellDate in
            if let cellDate {
              let dateStr = TodayDateHelper.format(date: cellDate, calendar: calendar)
              let isSelected = dateStr == selectedDate
              let isToday = dateStr == localToday
              let hasNotes = registeredDates.contains(dateStr)
              Button { onPick(dateStr) } label: {
                VStack(spacing: 3) {
                  Text("\(calendar.component(.day, from: cellDate))")
                    .font(.system(size: 15, weight: isSelected || isToday ? .semibold : .regular))
                    .foregroundStyle(isSelected ? TodayPalette.onAccentColor : (isToday ? TodayPalette.accentColor : TodayPalette.labelColor))
                  Circle()
                    .fill(hasNotes ? (isSelected ? TodayPalette.onAccentColor : TodayPalette.accentColor) : Color.clear)
                    .frame(width: 4.5, height: 4.5)
                }
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(
                  RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? TodayPalette.accentColor : (isToday ? TodayPalette.accentColor.opacity(0.12) : Color.clear))
                )
              }
              .buttonStyle(.plain)
              .accessibilityIdentifier("today-cal-day-\(dateStr)")
            } else {
              Color.clear.frame(height: 40)
            }
          }
        }
      }
      .padding(.horizontal, LodyLayout.screenPaddingX)
      .padding(.top, LodySpacing.lg)
      .padding(.bottom, LodySpacing.lg)
    }
    .tint(TodayPalette.accentColor)
    .accessibilityIdentifier("today-calendar-sheet")
  }

  private func quickPill(_ key: String, date: String, id: String) -> some View {
    let active = date == selectedDate
    return Button { onPick(date) } label: {
      Text(String(localized: String.LocalizationValue(key), bundle: .lody))
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(active ? TodayPalette.onAccentColor : TodayPalette.labelColor)
        .frame(maxWidth: .infinity, minHeight: 36)
        .background(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(active ? TodayPalette.accentColor : TodayPalette.cardFillColor)
        )
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier(id)
  }

  private func shiftMonth(_ delta: Int) {
    if let next = calendar.date(byAdding: .month, value: delta, to: displayedMonth) {
      displayedMonth = next
    }
  }

  private func monthCells() -> [Date?] {
    let comps = calendar.dateComponents([.year, .month], from: displayedMonth)
    guard let firstOfMonth = calendar.date(from: comps),
          let range = calendar.range(of: .day, in: .month, for: firstOfMonth) else { return [] }
    let firstWeekday = calendar.component(.weekday, from: firstOfMonth)
    let leadingBlanks = (firstWeekday - calendar.firstWeekday + 7) % 7
    var cells: [Date?] = Array(repeating: nil, count: leadingBlanks)
    for day in range {
      if let date = calendar.date(from: DateComponents(year: comps.year, month: comps.month, day: day)) {
        cells.append(date)
      }
    }
    return cells
  }
}

// MARK: - Member switcher sheet

@MainActor
enum TodayMemberSheetPresenter {
  static func present(
    members: [WorkspaceMember],
    selectedUserId: String,
    accountUserId: String,
    from controller: UIViewController,
    onSelect: @escaping (String) -> Void
  ) {
    let sheet = TodayMemberSheetController(
      members: members,
      selectedUserId: selectedUserId,
      accountUserId: accountUserId
    ) { picked in
      controller.dismiss(animated: true) {
        onSelect(picked)
      }
    }
    let nav = UINavigationController(rootViewController: sheet)
    if let presentation = nav.sheetPresentationController {
      presentation.detents = [.medium(), .large()]
      presentation.prefersGrabberVisible = true
    }
    controller.present(nav, animated: true)
  }
}

@MainActor
private final class TodayMemberSheetController: UITableViewController {
  private let members: [WorkspaceMember]
  private let selectedUserId: String
  private let accountUserId: String
  private let onSelect: (String) -> Void

  init(
    members: [WorkspaceMember],
    selectedUserId: String,
    accountUserId: String,
    onSelect: @escaping (String) -> Void
  ) {
    self.members = members
    self.selectedUserId = selectedUserId
    self.accountUserId = accountUserId
    self.onSelect = onSelect
    super.init(style: .insetGrouped)
    title = String(localized: "today.member.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.accessibilityIdentifier = "today-member-sheet"
    tableView.backgroundColor = TodayPalette.background
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "MemberCell")
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      systemItem: .close,
      primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) }
    )
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    members.count
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "MemberCell", for: indexPath)
    let member = members[indexPath.row]
    var config = UIListContentConfiguration.subtitleCell()
    config.text = member.name.isEmpty ? member.id : member.name
    if member.id == accountUserId {
      config.secondaryText = String(localized: "today.member.you", bundle: .lody)
    }
    config.image = UIImage(systemName: "person.crop.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22))
    config.imageProperties.tintColor = TodayPalette.accent
    cell.contentConfiguration = config
    cell.tintColor = TodayPalette.accent
    cell.accessoryType = member.id == selectedUserId ? .checkmark : .none
    cell.accessibilityIdentifier = "today-member-row-\(member.id)"
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    onSelect(members[indexPath.row].id)
  }
}

// MARK: - Convert to Task page (the new-session page, renamed, with an include-parent row)

/// The new-session page under Today's name: one navigation bar reading "Convert to Task" over
/// the note's breadcrumb, an include-parent switch above the computer and project lines, and
/// the node's text seeded into the composer.
@MainActor
final class TodayConvertTaskController: CreateSessionHostController {
  private let plainPrompt: String
  private let promptWithAncestors: String?
  private let includeParentSwitch = UISwitch()
  /// The text last put into the composer; the switch rewrites the prompt only while it is unedited.
  private var seededPrompt: String
  /// The seed as the editor reads it back, which may normalise the Markdown it was given.
  private var seededReadback: String?

  init(
    breadcrumbText: String,
    plainPrompt: String,
    promptWithAncestors: String?,
    hostParams: CreateSessionHostParams,
    service: CreateSessionService = .live,
    onCreatedSession: @escaping @MainActor (String) async throws -> Void
  ) {
    self.plainPrompt = plainPrompt
    self.promptWithAncestors = promptWithAncestors
    seededPrompt = promptWithAncestors ?? plainPrompt
    var params = hostParams
    params.initialText = seededPrompt
    params.relay = false
    params.pushed = false
    // Convert to Task stays on Today rather than transitioning into LodyChatView,
    // so there is no chat bubble to adopt a UIWindow send-handoff snapshot.
    params.sendHandoff = false
    super.init(params: params, service: service)
    let pageTitle = String(localized: "today.action.convertToTask", bundle: .lody)
    title = pageTitle
    form.headerTitle = pageTitle
    form.headerSubtitle = breadcrumbText
    if promptWithAncestors != nil { form.topAccessory = makeIncludeParentRow() }
    onCreated = { created in
      guard let session = created["session"] as? [String: Any], let id = session["id"] as? String else { return }
      try await onCreatedSession(id)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.accessibilityIdentifier = "today-convert-task-sheet"
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if seededReadback == nil, !composer.draftText.isEmpty { seededReadback = composer.draftText }
  }

  private func makeIncludeParentRow() -> UIView {
    let label = UILabel()
    label.text = String(localized: "today.convert.includeParents", bundle: .lody)
    label.font = LodyTextStyle.subhead.uiFont
    label.adjustsFontForContentSizeCategory = true
    label.textColor = LodyUIColor.textSecondary
    label.numberOfLines = 0
    label.isAccessibilityElement = false

    includeParentSwitch.isOn = true
    includeParentSwitch.accessibilityLabel = label.text
    includeParentSwitch.accessibilityIdentifier = "today-convert-include-parents"
    includeParentSwitch.setContentHuggingPriority(.required, for: .horizontal)
    includeParentSwitch.setContentCompressionResistancePriority(.required, for: .horizontal)
    includeParentSwitch.addAction(UIAction { [weak self] _ in self?.includeParentChanged() }, for: .valueChanged)

    let row = UIStackView(arrangedSubviews: [label, includeParentSwitch])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = LodySpacing.sm
    row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    return row
  }

  private func includeParentChanged() {
    guard let promptWithAncestors else { return }
    let current = composer.draftText
    guard current == seededPrompt || current == seededReadback else {
      // The user's own words win: keep them and leave the switch where it was.
      includeParentSwitch.setOn(!includeParentSwitch.isOn, animated: true)
      LodyToastOverlay.shared.show(message: String(localized: "today.convert.promptEdited", bundle: .lody), kind: .neutral)
      return
    }
    seededPrompt = includeParentSwitch.isOn ? promptWithAncestors : plainPrompt
    composer.replaceSeededDraft(seededPrompt)
    seededReadback = composer.draftText
  }
}
