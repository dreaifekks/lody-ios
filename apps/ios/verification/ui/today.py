"""Today daily outline: 1:1 compact spacing (r=16+depth*18), linear chevrons, invisible expanded non-overlapping hit targets, tight wrapped @Session mentions, edit toolbar (incl. Focus), Focus push & breadcrumbs, Calendar sheet, E2EE lock, and promoted Settings state."""
import sys
import time
from driver import UI

ui = UI(*sys.argv[1:])


def center(node):
    frame = node['frame']
    return ('-x', str(frame['x'] + frame['width'] / 2), '-y', str(frame['y'] + frame['height'] / 2))


def center_x(node):
    frame = node['frame']
    return frame['x'] + frame['width'] / 2


def has_id(items, identifier):
    return any(item.get('AXUniqueId') == identifier for item in items)


# 1. Pure browse cold start (Spec 3B): all 6 node states visible, collapsed children hidden, NO keyboard.
n1_lead = ui.element('today-row-lead-n-1')  # Todo expanded parent (chevron.down + ☐)
n1_todo = ui.element('today-row-todo-n-1')
n1_text = ui.element('today-row-text-n-1')
n2_lead = ui.element('today-row-lead-n-2')  # Regular leaf (•) at depth 1
n2_text = ui.element('today-row-text-n-2')
n3_lead = ui.element('today-row-lead-n-3')  # Todo leaf (• + ☑) at depth 1
n3_todo = ui.element('today-row-todo-n-3')
n3_text = ui.element('today-row-text-n-3')
n4_lead = ui.element('today-row-lead-n-4')  # Todo collapsed parent (chevron.right + ☐)
n4_todo = ui.element('today-row-todo-n-4')
n7_lead = ui.element('today-row-lead-n-7')  # Regular expanded parent (chevron.down)
n7_text = ui.element('today-row-text-n-7')
n8_lead = ui.element('today-row-lead-n-8')  # Regular leaf child under n-7 (•)
n9_lead = ui.element('today-row-lead-n-9')  # Regular collapsed parent (chevron.right)

state = ui.state()
assert ui.visible_keyboard(state) is None, 'Cold start Today must not open keyboard (Spec 3B)'
assert not has_id(state, 'today-row-text-n-5'), 'Collapsed todo children must start hidden'
assert not has_id(state, 'today-row-text-n-6'), 'Collapsed todo children must start hidden'
assert not has_id(state, 'today-row-text-n-10'), 'Collapsed regular children must start hidden'
assert not has_id(state, 'today-row-fold-n-1'), 'Trailing fold button must be removed'
assert not has_id(state, 'today-row-fold-n-4'), 'Trailing fold button must be removed'

# 1:1 exact spacing & invisible expanded non-overlapping hit targets (`r = 16 + depth * 18`).
# Depth 0 (`r = 16`): tree hit = [8..32] (w=24, h=40), todo hit = [32..62] (w=30, h=40).
assert abs(n1_lead['frame']['x'] - 8) <= 1.0, n1_lead['frame']
assert abs(n1_lead['frame']['width'] - 24) <= 1.0, n1_lead['frame']
assert abs(n1_lead['frame']['height'] - 40) <= 1.0, n1_lead['frame']
assert abs(n1_todo['frame']['x'] - 32) <= 1.0, n1_todo['frame']
assert abs(n1_todo['frame']['width'] - 30) <= 1.0, n1_todo['frame']
assert abs(n1_todo['frame']['height'] - 40) <= 1.0, n1_todo['frame']
# Seamless boundary at r + 16 = 32 (zero overlap, zero dead gap).
assert abs((n1_lead['frame']['x'] + n1_lead['frame']['width']) - n1_todo['frame']['x']) <= 0.5

# Depth 1 (`r = 34`): tree hit = [22..50] (w=28, h=40), todo hit = [50..80] (w=30, h=40).
assert abs(n2_lead['frame']['x'] - 22) <= 1.0, n2_lead['frame']
assert abs(n2_lead['frame']['width'] - 28) <= 1.0, n2_lead['frame']
assert abs(n3_todo['frame']['x'] - 50) <= 1.0, n3_todo['frame']
assert abs((n3_lead['frame']['x'] + n3_lead['frame']['width']) - n3_todo['frame']['x']) <= 0.5

# Exact text start coordinates: regular `r + 20` (36 at d=0, 54 at d=1); todo `r + 46` (62 at d=0, 80 at d=1).
assert abs(n7_text['frame']['x'] - 36) <= 1.0, n7_text['frame']
assert abs(n1_text['frame']['x'] - 62) <= 1.0, n1_text['frame']
assert abs(n2_text['frame']['x'] - 54) <= 1.0, n2_text['frame']
assert abs(n3_text['frame']['x'] - 80) <= 1.0, n3_text['frame']

# Uniform 18pt/level indent delta between depth 0 and depth 1 text/todo origins.
assert abs((n2_text['frame']['x'] - n7_text['frame']['x']) - 18) <= 1.0
assert abs((n3_todo['frame']['x'] - n1_todo['frame']['x']) - 18) <= 1.0
# Non-todo rows must NOT render a todo checkbox.
assert not has_id(state, 'today-row-todo-n-2')
assert not has_id(state, 'today-row-todo-n-7')
ui.capture('browse-initial')

# 2. Column 1 ▸/▾ expands & collapses BOTH todo parents (n-4) and regular parents (n-9) in place.
ui.axe('tap', *center(n4_lead), '--post-delay', '.4')
ui.element('today-row-text-n-5')
ui.element('today-row-text-n-6')
# Zero horizontal shift on todo checkbox when parent toggles collapsed <-> expanded.
assert abs(center_x(ui.element('today-row-todo-n-4')) - center_x(n4_todo)) < 0.5
ui.capture('expanded-children')
ui.axe('tap', *center(ui.element('today-row-lead-n-4')), '--post-delay', '.4')
ui.wait(lambda items: not has_id(items, 'today-row-text-n-5'), 'Collapsed todo children did not hide again')

ui.axe('tap', *center(ui.element('today-row-lead-n-9')), '--post-delay', '.4')
ui.element('today-row-text-n-10')
ui.axe('tap', *center(ui.element('today-row-lead-n-9')), '--post-delay', '.4')
ui.wait(lambda items: not has_id(items, 'today-row-text-n-10'), 'Collapsed regular child did not hide again')

# 3. Column 2 ☐ toggles todo state independently without collapsing n-1's children.
ui.axe('tap', *center(n1_todo), '--post-delay', '.4')
ui.element('today-row-text-n-2')  # Child stays expanded
ui.axe('tap', *center(ui.element('today-row-todo-n-1')), '--post-delay', '.4')  # Restore open

# 4. Browse-mode tap on flowing @Session mention opens popover WITHOUT keyboard (Spec 4A).
n2_frame = ui.element('today-row-text-n-2')['frame']
ui.axe(
    'tap',
    '-x', str(n2_frame['x'] + min(n2_frame['width'] * 0.45, 130)),
    '-y', str(n2_frame['y'] + 14),
    '--post-delay', '.5',
)
ui.wait(
    lambda items: next((i for i in items if i.get('AXUniqueId') == 'today-session-popover'), None),
    'Browse-mode @Session tap did not open popover',
)
assert ui.visible_keyboard(ui.state()) is None, 'Browse-mode @Session popover must not open keyboard'
ui.element('today-pop-open')
ui.element('today-pop-copy')
ui.capture('session-popover')
ui.axe('tap', '-x', '24', '-y', '120', '--post-delay', '.4')
ui.wait(lambda items: not has_id(items, 'today-session-popover'), 'Session popover did not dismiss')

# 5. Edit mode: toolbar includes Focus button (`today-tb-focus`) + edit-mode @Session tap reveals Open/Status.
n2_frame = ui.element('today-row-text-n-2')['frame']
ui.axe('tap', '-x', str(n2_frame['x'] + 14), '-y', str(n2_frame['y'] + 14), '--post-delay', '.6')
ui.wait(lambda items: has_id(items, 'today-nav-done'), 'Edit-mode Done button missing')
ui.element('today-nav-undo')
ui.element('today-nav-redo')
ui.element('today-tb-indent')
ui.element('today-tb-todo')
ui.element('today-tb-focus')
ui.element('today-tb-dismiss')
ui.axe('tap', '-x', str(n2_frame['x'] + min(n2_frame['width'] * 0.45, 130)), '-y', str(n2_frame['y'] + 14), '--post-delay', '.5')
ui.element('today-tb-mention-open')
ui.element('today-tb-mention-status')
ui.capture('edit-mode')
ui.axe('tap', *center(ui.element('today-nav-done')), '--post-delay', '.5')
ui.wait(lambda items: not has_id(items, 'today-nav-done'), 'Done did not exit edit mode')

# 6. Tapping leaf `•` pushes Focus view for BOTH regular leaf (n-2) and todo leaf (n-3).
ui.axe('tap', *center(ui.element('today-row-lead-n-2')), '--post-delay', '.6')
ui.element('today-focus-node-n-2')
ui.element('today-focus-breadcrumbs')
ui.element('today-focus-hero')
ui.element('today-focus-ancestors')
ui.capture('focus-view')
ui.axe('tap', '--wait-timeout', '5', '--id', 'BackButton', '--post-delay', '.6')
ui.element('today-row-text-n-1')

ui.axe('tap', *center(ui.element('today-row-lead-n-3')), '--post-delay', '.6')
ui.element('today-focus-node-n-3')
ui.axe('tap', '--wait-timeout', '5', '--id', 'BackButton', '--post-delay', '.6')
ui.element('today-row-text-n-1')

# 7. Calendar sheet (Yesterday / Today / Tomorrow).
ui.axe('tap', *center(ui.element('today-nav-calendar')), '--post-delay', '.6')
ui.element('today-calendar-sheet')
ui.element('today-cal-yesterday')
ui.element('today-cal-today')
ui.element('today-cal-tomorrow')
ui.capture('calendar-sheet')
ui.axe('tap', *center(ui.element('today-cal-yesterday')), '--post-delay', '.6')
ui.element('today-back-to-today')
ui.capture('jumped-yesterday')
ui.axe('tap', *center(ui.element('today-back-to-today')), '--post-delay', '.5')

# 8. E2EE lock screen guard (plaintext-only gate).
ui.open_case('today-e2ee-preview')
ui.element('today-e2ee-lock')
ui.capture('e2ee-lock')

# 9. Settings no longer shows Experimental features or Today experiment toggle.
ui.open_case('settings-baseline-live')
ui.element('settings-baseline-ready')
for _ in range(4):
    if has_id(ui.state(), 'developer-mode:toggle'):
        break
    ui.axe('drag', '--start-x', '200', '--start-y', '640', '--end-x', '200', '--end-y', '240', '--duration', '0.35', '--post-delay', '.3')
ui.element('developer-mode:toggle')
settings_state = ui.state()
assert not has_id(settings_state, 'experimental-features:toggle'), 'Experimental features toggle must be removed'
assert not has_id(settings_state, 'today-experiment:toggle'), 'Today experiment toggle must be removed'
ui.capture('settings-no-today-gate')

print('PASS: 1:1 compact Today spacing (r=16+depth*18), linear chevrons, expanded non-overlapping hit targets, tight wrapped @Session highlights, toolbar Focus, Focus push, Calendar, E2EE lock, and promoted Settings verified.')
