"""iPad pinned Today column: three-column layout, sash resize, sidebar toggle handoff, mention open, rotation, compact fallback, and unpin."""
import sys

from driver import UI
import catalog
import pad
import rotation


ui = UI(sys.argv[1], sys.argv[2])


def labeled(label):
    return ui.wait(
        lambda items: next((item for item in items if item.get('AXLabel') == label), None),
        f'Missing {label}',
    )


def tap_frame(frame, delay='.7'):
    ui.axe(
        'tap',
        '-x', str(frame['x'] + frame['width'] / 2),
        '-y', str(frame['y'] + frame['height'] / 2),
        '--tap-style', 'physical',
        '--post-delay', delay,
    )


def has_id(items, identifier):
    return any(item.get('AXUniqueId') == identifier for item in items)


ui.element('ipad-detail-placeholder')
rotation.rotate(ui, 'landscape')
try:
    pad.show_list(ui)
    ui.axe('tap', '--label', catalog.text('inbox.settings.section.view'), '--post-delay', '.3')
    ui.axe('tap', '--label', catalog.text('home.scope.team'), '--post-delay', '.5')
    ui.element('ui-design')

    # 1. Open Today in detail column (unpinned) and verify the Pin button appears.
    ui.axe('tap', '--id', 'home-tab-today', '--tap-style', 'physical', '--post-delay', '.9')
    ui.element('today-outline-list')
    pin_button = ui.element('today-nav-pin')
    assert pin_button.get('AXLabel') == catalog.text('today.action.pin'), pin_button
    ui.capture('landscape-today-detail')

    # 2. Pin Today -> three columns: Chats | Today | Detail.
    tap_frame(pin_button['frame'], '.9')
    today_col = ui.element('ipad-today-pinned')['frame']
    panel = ui.element('ipad-panel')['frame']
    detail = ui.element('ipad-detail')['frame']
    assert today_col['x'] >= panel['x'] + panel['width'] - 1, (panel, today_col)
    assert detail['x'] >= today_col['x'] + today_col['width'] - 1, (today_col, detail)
    assert today_col['width'] >= 280, today_col
    assert ui.element('today-nav-pin').get('AXLabel') == catalog.text('today.action.unpin')
    ui.capture('landscape-three-columns')

    # 3. Open a session from Chats -> session fills main column while Today stays pinned.
    ui.axe('tap', '--id', 'ui-design', '--tap-style', 'physical', '--post-delay', '1')
    ui.element('session-input')
    ui.element('ipad-today-pinned')
    composer = ui.element('session-input')['frame']
    today_col = ui.element('ipad-today-pinned')['frame']
    assert composer['x'] >= today_col['x'] + today_col['width'] - 1, (today_col, composer)
    ui.capture('landscape-today-and-session')

    # 4. Resize the pinned Today column via the divider sash.
    sash = ui.element('today-pinned-sash')['frame']
    start_x = sash['x'] + sash['width'] / 2
    mid_y = sash['y'] + min(sash['height'] / 2, 240)
    ui.axe(
        'drag',
        '--start-x', str(round(start_x)),
        '--start-y', str(round(mid_y)),
        '--end-x', str(round(start_x + 60)),
        '--end-y', str(round(mid_y)),
        '--duration', '.4',
        '--post-delay', '.6',
    )
    resized_today = ui.element('ipad-today-pinned')['frame']
    assert resized_today['width'] > today_col['width'] + 20, (today_col, resized_today)
    ui.capture('landscape-resized')

    # 5. Hide the Chats sidebar -> sidebar toggle sits on Today, Today shifts to the leading edge.
    tap_frame(labeled(catalog.system('hideSidebar'))['frame'], '.7')
    show_btn = labeled(catalog.system('showSidebar'))
    hidden_today = ui.element('ipad-today-pinned')['frame']
    assert hidden_today['x'] < 10, hidden_today
    assert show_btn['frame']['x'] < hidden_today['x'] + 100, (show_btn, hidden_today)
    ui.element('session-input')
    ui.capture('landscape-sidebar-hidden')

    # Show sidebar again -> three columns restored.
    tap_frame(show_btn['frame'], '.7')
    labeled(catalog.system('hideSidebar'))
    ui.element('ipad-panel')
    ui.element('ipad-today-pinned')

    # 6. Tapping Today in InboxPadBar while pinned keeps the open conversation intact.
    ui.axe('tap', '--id', 'home-tab-today', '--tap-style', 'physical', '--post-delay', '.6')
    ui.element('session-input')
    ui.element('ipad-today-pinned')

    # 7. Tapping a @Session mention inside pinned Today opens it in the right main column.
    n3_text = ui.element('today-row-text-n-3')['frame']
    ui.axe(
        'tap',
        '-x', str(n3_text['x'] + min(n3_text['width'] * 0.55, 130)),
        '-y', str(n3_text['y'] + 14),
        '--post-delay', '.6',
    )
    ui.element('today-session-popover')
    ui.axe('tap', '--id', 'today-pop-open', '--tap-style', 'physical', '--post-delay', '1')
    ui.element('ipad-today-pinned')
    ui.element('session-input')
    ui.capture('landscape-mention-opened')

    # 8. Opening an Inspector panel yields Today cleanly and restores it when closed.
    close_panel = catalog.text('accessibility.closePanel')
    ui.open_case('home-file-preview')
    labeled(close_panel)
    ui.wait(lambda items: not has_id(items, 'ipad-today-pinned') or None, 'Pinned Today must yield while Inspector is open')
    tap_frame(labeled(close_panel)['frame'], '.8')
    ui.element('ipad-today-pinned')
    ui.element('session-input')

    # 9. Portrait (tall) keeps Today | Session side-by-side.
    rotation.restore_portrait(ui)
    portrait_today = ui.element('ipad-today-pinned')['frame']
    portrait_composer = ui.element('session-input')['frame']
    assert portrait_composer['x'] >= portrait_today['x'] + portrait_today['width'] - 1, (portrait_today, portrait_composer)
    ui.capture('portrait-today-and-session')

    # 10. Compact width hides pinned Today; returning to regular restores it automatically.
    rotation.set_width(ui, 'compact')
    ui.element('BackButton')
    assert not has_id(ui.state(), 'ipad-today-pinned'), 'Pinned Today must hide in compact width'
    rotation.set_width(ui, 'regular')
    ui.element('ipad-today-pinned')
    ui.element('session-input')

    # 11. Unpinning hides Today while preserving the open session in the main column.
    tap_frame(ui.element('today-nav-pin')['frame'], '.8')
    ui.wait(lambda items: not has_id(items, 'ipad-today-pinned') or None, 'Pinned Today did not unpin')
    ui.element('session-input')
    ui.capture('unpinned-session-kept')
finally:
    rotation.set_width(ui, 'system')
    rotation.restore_portrait(ui)

print('PASS: iPad pinned Today column works across 3-column landscape, resize, sidebar toggle, mentions, portrait, compact fallback and unpin.')
