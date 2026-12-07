"""Real native links open catalog sessions above one Home, including repeated opens and cold starts."""
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from driver import UI, allow_custom_scheme
import catalog

udid = sys.argv[1]
ui = UI(udid, sys.argv[2])


def stack(expected):
    wants_session = len(expected) > 1
    def matches(items):
        session = any(i.get('AXUniqueId') == 'session-input' for i in items)
        return session == wants_session
    ui.wait(matches, f'Expected native {"session" if wants_session else "home"} above one shell root')


def swipe_back():
    # Explicit touch moves reach UIKit's interactive pop on iOS 27.
    ui.axe('drag', '--start-x', '2', '--start-y', '450', '--end-x', '365',
           '--end-y', '450', '--duration', '.5', '--post-delay', '1')


_scheme_allowed = False


def open_url(path):
    global _scheme_allowed
    subprocess.run(['xcrun', 'simctl', 'openurl', udid, f'lody:///{path}'], check=True, timeout=30)
    # First use of the custom scheme shows a SpringBoard confirmation. describe-ui
    # hangs on that alert, so tap Open without reading the tree. Later links must
    # not spend 8s per missing label or tap through the home catalog.
    if _scheme_allowed:
        time.sleep(0.5)
        return
    allow_custom_scheme(ui)
    _scheme_allowed = True


def find_id(items, identifier):
    return next((i for i in items if i.get('AXUniqueId') == identifier), None)


def session(title):
    def matches(items):
        has_input = any(i.get('AXUniqueId') == 'session-input' for i in items)
        has_title = any(i.get('AXUniqueId') == 'chat-navigation-title' and title in (i.get('AXLabel') or '') for i in items)
        return items if has_input and has_title else None
    return ui.wait(matches, f'Missing session titled {title} above Home')


embedded = bool(os.environ.get('LODY_UI_NATIVE'))
_root_swiped = False


def home(name):
    label = catalog.workspace_switch('我的超长工作区名称不能折行')
    settings_label = catalog.text('inbox.settings.section.view')

    def home_items(items):
        if any(i.get('AXUniqueId') == 'session-input' for i in items):
            return None
        button = next((i for i in items if i.get('AXLabel') == label and i.get('type') == 'Button'), None)
        settings = next((i for i in items if i.get('AXLabel') == settings_label and i.get('type') == 'Button'), None)
        if button is None or settings is None:
            return None
        return (button, settings)

    button, settings = ui.wait(home_items, 'Workspace button disappeared')
    frame = button['frame']
    assert frame['width'] > 200 and frame['height'] >= 44, frame
    assert frame['x'] + frame['width'] <= settings['frame']['x'], 'Workspace overlaps navigation actions'
    time.sleep(.5)
    global _root_swiped
    if not embedded or not _root_swiped:
        settled_items = ui.state()
    else:
        settled_items = ui.capture(name)
    settled = next(i['frame'] for i in settled_items if i.get('AXLabel') == label and i.get('type') == 'Button')
    assert all(abs(frame[key] - settled[key]) < 1 for key in ('x', 'y', 'width', 'height')), 'Workspace button moved after settling'
    assert not find_id(settled_items, 'BackButton'), 'Home has a back button'
    if not embedded or not _root_swiped:
        swipe_back()
        stack(['index'])
        _root_swiped = True
        ui.capture(name, reuse_state=True)


home('initial-home')
# Recreate the process with the same offline launch contract to cover startup
# ordering between native header configuration and the workspace props.
for index in range(2 if embedded else 3):
    subprocess.run(['xcrun', 'simctl', 'terminate', udid, 'ai.lody.mobile'], check=True, timeout=30)
    ui.invalidate_axe()
    launch = ['xcrun', 'simctl', 'launch', udid, 'ai.lody.mobile', '--ui-verify', '--ui-verify-home', '--ui-verify-session-tabs',
              '-AppleLanguages', f'({catalog.LANGUAGE})',
              '-AppleLocale', 'en_US' if catalog.LANGUAGE == 'en' else 'zh_CN']
    launch.append('--ui-verify-tab-unread')
    subprocess.run(launch, check=True, timeout=30)
    ui.element('ui-verify-ready', timeout=90)
    home(f'cold-home-{index}')
# iOS 18 aborted when a link replaced the open conversation: Home's queued pop and the
# detail navigation's queued swap both ran inside the keyboard-guide layout pass.
open_url('ui-home/sessions/ui-design')
session('首页交互设计')
open_url('ui-home/sessions/ui-chat')
session('纯对话草稿')
relinked_items = ui.capture('relinked-open-session', reuse_state=True)
relinked_back = find_id(relinked_items, 'BackButton')
assert relinked_back, 'Missing BackButton'
ui.tap_frame(relinked_back['frame'], post_delay='1', tap_style='simulator')
stack(['index'])
# Exercise the production row push, then cancel an edge pop before completing
# it. The recording also covers toolbar retirement during the push itself.
# Separate HID down/up events can become a long press on a busy CI Simulator.
ui.axe('tap', '--label', '首页交互设计', '--tap-style', 'simulator', '--post-delay', '.6')
session('首页交互设计')
search_label = catalog.text('search.field.placeholder')


def no_home_search(items=None):
    current = ui.state() if items is None else items
    assert not any((i.get('AXValue') == search_label or (i.get('AXLabel') == search_label and i.get('type') == 'Button')) for i in current), 'Home search leaked over the session'


pushed_items = ui.capture('toolbar-pushed', reuse_state=True)
no_home_search(pushed_items)

def conversation_header_geometry(items=None):
    current = ui.state() if items is None else items
    back_nodes = [i for i in current if i.get('AXUniqueId') == 'BackButton']
    assert len(back_nodes) == 1, f'Expected one conversation BackButton, found {back_nodes}'
    back_node = back_nodes[0]
    title_node = find_id(current, 'chat-navigation-title')
    assert title_node, 'Missing chat-navigation-title'
    back = back_node['frame']
    title = title_node['frame']
    assert back['width'] >= 44 and back['height'] >= 44, back
    return (title['x'] - back['x'], title['y'] - back['y'], title['width'], back['width'])

def held_pop():
    container = Path(subprocess.check_output(['xcrun', 'simctl', 'get_app_container', udid, 'ai.lody.mobile', 'data'], text=True).strip())
    signal = container / 'tmp/lody-header-mid.json'
    evidence = container / 'tmp/lody-header-transition.json'
    signal.unlink(missing_ok=True)
    evidence.unlink(missing_ok=True)
    # Non-back drags must not even start a navigation transition.
    for start, end in [((200, 600), (200, 350)), ((300, 450), (80, 450))]:
        ui.axe('drag', '--start-x', str(start[0]), '--start-y', str(start[1]),
               '--end-x', str(end[0]), '--end-y', str(end[1]), '--duration', '.5', '--post-delay', '.6')
        assert not evidence.exists(), 'A non-back drag started a pop'
    process = subprocess.Popen(['axe', 'drag', '--udid', udid, '--start-x', '2', '--start-y', '450',
                                '--end-x', '160', '--end-y', '450', '--duration', '8', '--steps', '4'])
    try:
        deadline = time.monotonic() + 25
        while not signal.exists() and process.poll() is None and time.monotonic() < deadline:
            time.sleep(.05)
        assert signal.exists(), 'No held interactive transition was observed'
        subprocess.run(['xcrun', 'simctl', 'io', udid, 'screenshot', str(ui.output / 'header-held.png')], check=True, timeout=20)
        assert process.wait(timeout=25) == 0
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
    deadline = time.monotonic() + 5
    while not evidence.exists() and time.monotonic() < deadline:
        time.sleep(.05)
    result = json.loads(evidence.read_text())
    (ui.output / 'header-transition.json').write_text(json.dumps(result))
    assert result['cancelled'], 'Short held drag must cancel'
    samples = [row for row in result['samples'] if .1 < row[0] < .8]
    assert samples and max(row[1] for row in samples) > 20, 'Page never moved'
    for column in (3, 5, 7):
        assert max(row[column] for row in samples) - min(row[column] for row in samples) < 1, ('Header moved relative to page', column)
    assert max(row[2] for row in samples) - min(row[2] for row in samples) > 20, 'Back remained screen-owned'

header_before_cancel = conversation_header_geometry(pushed_items)
held_pop()
session('首页交互设计')
cancelled_items = ui.capture('toolbar-pop-cancelled', reuse_state=True)
no_home_search(cancelled_items)
header_after_cancel = conversation_header_geometry(cancelled_items)
assert all(abs(before - after) < 1 for before, after in zip(header_before_cancel, header_after_cancel)), (
    'Cancelled pop changed relative back/title geometry', header_before_cancel, header_after_cancel)
# A second cancellation must not accumulate offsets.
ui.axe('drag', '--start-x', '2', '--start-y', '450', '--end-x', '65',
       '--end-y', '450', '--duration', '1', '--post-delay', '.6')
second_cancel_items = session('首页交互设计')
assert all(abs(before - after) < 1 for before, after in zip(header_before_cancel, conversation_header_geometry(second_cancel_items)))

# A deeper native file page must keep its own bar and return to the page-owned header.
open_url('debug?verifyCase=home-file-preview')
file_row = 'diff-preview:changes:docs/superpowers/.diff-check.md'
row = ui.element(file_row)
ui.tap_frame(row['frame'], post_delay='.6')
ui.wait(
    lambda items: items if find_id(items, 'diff-toolbar-stats') and find_id(items, 'BackButton') else None,
    'Missing diff-toolbar-stats or BackButton',
)
ui.capture('native-detail', reuse_state=True)
swipe_back()
ui.element(file_row)
# Portrait detail roots are native sheets; dismiss the sheet, not its root stack.
ui.axe('drag', '--start-x', '200', '--start-y', '100', '--end-x', '200',
       '--end-y', '820', '--duration', '.5', '--post-delay', '1')
ui.wait(lambda items: not any(i.get('AXUniqueId') == file_row for i in items), 'Detail sheet did not dismiss')
session('首页交互设计')
returned_items = ui.capture('detail-returned', reuse_state=True)
assert all(abs(before - after) < 1 for before, after in zip(header_before_cancel, conversation_header_geometry(returned_items)))

# The header dot announces unseen output in other Tabs. Working status belongs
# to each row in the expanded panel, even after all background output is viewed.
unread = catalog.text('session.relations.unread')
tabs = find_id(returned_items, 'chat-directory-tabs') or ui.element('chat-directory-tabs')
assert tabs.get('AXValue') == unread
ui.tap_frame(tabs['frame'], post_delay='.3')
ui.wait(
    lambda items: items if find_id(items, 'tab:ui-history-tab') and find_id(items, 'tab:ui-unread-tab') else None,
    'Missing tab:ui-history-tab or tab:ui-unread-tab',
)
panel_items = ui.capture('tab-panel-working-and-unread', reuse_state=True)
history_tab = find_id(panel_items, 'tab:ui-history-tab')
assert history_tab, 'Missing tab:ui-history-tab'
ui.tap_frame(history_tab['frame'], post_delay='.3')
session('Waiting for tab history')
bg_items = ui.capture('tab-background-unread', reuse_state=True)
tabs = find_id(bg_items, 'chat-directory-tabs')
assert tabs and tabs.get('AXValue') == unread
ui.tap_frame(tabs['frame'], post_delay='.3')
ui.tap_frame(ui.element('tab:ui-unread-tab')['frame'], post_delay='.3')
unread_session_items = session('Unread tab output')
tabs = find_id(unread_session_items, 'chat-directory-tabs') or ui.element('chat-directory-tabs')
assert not tabs.get('AXValue'), 'The selected Tab must not light the header dot'
ui.tap_frame(tabs['frame'], post_delay='.3')
ui.tap_frame(ui.element('tab:ui-design')['frame'], post_delay='.3')
session('首页交互设计')
working_items = ui.capture('tab-working-without-unread-dot', reuse_state=True)
working_tabs = find_id(working_items, 'chat-directory-tabs')
assert working_tabs and not working_tabs.get('AXValue'), 'Local viewing must clear the dot while the other Tab is still working'

swipe_back()
home('toolbar-returned')
ui.wait(lambda items: any((i.get('AXValue') == search_label or (i.get('AXLabel') == search_label and i.get('type') == 'Button')) for i in items), 'Home search did not return')

for index in range(1 if embedded else 2):
    open_url('ui-home/sessions/ui-design')
    session('首页交互设计')
    ui.capture(f'linked-session-{index}', reuse_state=True)
    ui.axe('drag', '--start-x', '80', '--start-y', '450', '--end-x', '385',
           '--end-y', '450', '--duration', '.5', '--post-delay', '1')
    home(f'returned-{index}')

# A fresh link while a session is already open replaces the external path above Home.
open_url('ui-home/sessions/ui-design')
session('首页交互设计')
open_url('ui-home/sessions/ui-chat')
session('纯对话草稿')
relinked_final = ui.capture('relinked-session', reuse_state=True)
final_back = find_id(relinked_final, 'BackButton')
assert final_back, 'Missing BackButton'
ui.tap_frame(final_back['frame'], post_delay='1', tap_style='simulator')
home('relinked-return')

print('PASS: warm, cold, toolbar and relinked session links return to one Home.')

# Exercise the real page-owned header over a long transcript without fixture controls.
open_url('debug?verifyCase=send-header-preview')
ui.wait(
    lambda items: items if find_id(items, 'session-input') and any('The first check is an ordinary new turn' in (i.get('AXLabel') or '') for i in items) else None,
    'Header fixture transcript did not load',
)
resting_items = ui.capture('transparent-header-resting', reuse_state=True)
header_node = find_id(resting_items, 'chat-navigation-title')
transcript_node = find_id(resting_items, 'chat-transcript')
assert header_node and 'Studio MacBook Pro' in header_node.get('AXLabel', ''), 'Missing machine subtitle'
assert transcript_node, 'Missing chat-transcript'
header = header_node['frame']
transcript = transcript_node['frame']
assert transcript['y'] < header['y'] + header['height'], 'Transcript no longer underlaps the header'
assert not find_id(resting_items, 'send-connect'), 'Debug controls obscure the header'
# Scroll quickly from the margin so a busy CI Simulator cannot turn a slow drag over prose into text selection.
ui.axe('drag', '--start-x', '390', '--start-y', '320', '--end-x', '390',
       '--end-y', '620', '--duration', '.3', '--post-delay', '1')
ui.element('chat-scroll-to-bottom')
underlap_items = ui.capture('transparent-header-underlap', reuse_state=True)
after_node = find_id(underlap_items, 'chat-navigation-title')
assert after_node, 'Missing chat-navigation-title'
after = after_node['frame']
assert all(abs(header[key] - after[key]) < 1 for key in ('x', 'y', 'width', 'height')), 'Scrolling moved the header'
print('PASS: transparent header stays fixed over scrolled content; inspect the native soft edge visually.')
