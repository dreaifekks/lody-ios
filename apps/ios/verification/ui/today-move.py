"""Cross-day drag and Move to today through the native outline."""
import sys
from concurrent.futures import ThreadPoolExecutor
from driver import UI

ui = UI(*sys.argv[1:])


def center(node):
    frame = node['frame']
    return ('-x', str(frame['x'] + frame['width'] / 2), '-y', str(frame['y'] + frame['height'] / 2))


def has_id(items, identifier):
    return any(item.get('AXUniqueId') == identifier for item in items)


def open_node_menu(row_id):
    row = ui.element(row_id)
    _, _, _, y = center(row)
    ui.axe('touch', '-x', '26', '-y', y, '--down', '--up', '--delay', '.65')
    return menu_action('Select')


def menu_action(title):
    return ui.wait(lambda items: next((n for n in items if n.get('AXLabel') == title), None),
                   f'Today node menu is missing {title}')


open_node_menu('today-row-text-n-1')
assert not any(n.get('AXLabel') == 'Move to today' for n in ui.state())
ui.capture('today-node-menu')
ui.axe('tap', '-x', '24', '-y', '173')
ui.wait(lambda items: not any(n.get('AXLabel') == 'Select' for n in items), 'Today menu did not dismiss')
ui.axe('tap', *center(ui.element('today-nav-calendar')))
ui.axe('tap', *center(ui.element('today-cal-yesterday')))
ui.element('today-back-to-today')
open_node_menu('today-row-text-y-1')
menu_action('Move to today')
ui.capture('earlier-node-menu')
ui.axe('tap', *center(menu_action('Select')))
ui.axe('tap', *center(ui.element('today-row-text-y-2')))
ui.wait(lambda items: any(n.get('AXLabel') == '2 selected' for n in items), 'Two earlier rows were not selected')
today_batch = ui.element('today-batch-move-to-today')
bar = ui.element('today-batch-bar')['frame']
actions = ('move-to-today', 'todo', 'indent', 'outdent', 'up', 'down', 'convert', 'copy', 'delete')
for action in actions:
    frame = ui.element(f'today-batch-{action}')['frame']
    assert frame['x'] >= bar['x'] and frame['x'] + frame['width'] <= bar['x'] + bar['width']
    assert frame['width'] >= 44 and frame['height'] >= 44
ui.capture('narrow-batch-bar')
ui.axe('tap', *center(today_batch))
moved = ui.element('today-row-text-y-1')
ui.element('today-batch-bar')
assert ui.element('today-row-text-n-9')['frame']['y'] < moved['frame']['y']
assert moved['frame']['y'] < ui.element('today-row-text-y-2')['frame']['y']
assert not has_id(ui.state(), 'today-batch-move-to-today')
ui.capture('moved-to-today-selected')
ui.axe('tap', *center(ui.element('today-batch-done')))
ui.wait(lambda items: not has_id(items, 'today-batch-bar'), 'Batch mode did not end')
source = ui.element('today-row-text-y-3')['frame']
target = ui.element('today-row-text-y-1')['frame']
viewport = ui.element('today-stream-page')['frame']
edge = str(viewport['x'] + viewport['width'] - 10)
with ThreadPoolExecutor(max_workers=1) as executor:
    drag = executor.submit(ui.axe, 'drag', '--start-x', edge, '--start-y', str(source['y'] + source['height'] / 2),
                           '--end-x', edge, '--end-y', str(target['y'] + 2), '--hold', '.65', '--duration', '2.6')
    card = ui.element('today-drag-card')['frame']
    assert card['x'] >= viewport['x'] and card['x'] + card['width'] <= viewport['x'] + viewport['width']
    ui.capture('right-edge-cross-day-drag')
    drag.result()
ui.wait(lambda items: not any((node.get('AXLabel') or '') == 'Yesterday' for node in items),
        'The last earlier note should move to today')
assert not has_id(ui.state(), 'today-batch-bar')
ui.capture('cross-day-drag-result')

ui.open_case('today-move-preview')
ui.element('today-row-text-n-1')
ui.axe('tap', *center(ui.element('today-nav-calendar')))
ui.axe('tap', *center(ui.element('today-cal-yesterday')))
ui.element('today-back-to-today')
open_node_menu('today-row-text-y-1')
ui.axe('tap', *center(menu_action('Move to today')))
ui.wait(lambda items: any(node.get('AXLabel') == 'Moved to today' for node in items),
        'Moving from the sheet should show a confirmation')
state = ui.state()
assert has_id(state, 'today-back-to-today')
assert not has_id(state, 'today-batch-bar') and not has_id(state, 'today-row-text-y-1')
ui.capture('node-sheet-move-toast')
