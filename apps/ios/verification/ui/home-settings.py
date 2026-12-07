"""Native Home Settings tab, Debug return and a nested settings page."""
import sys
import subprocess
from driver import UI
import catalog

ui = UI(*sys.argv[1:])
workspace_name = '我的超长工作区名称不能折行'
avatar_label = catalog.workspace_switch(workspace_name)


def find_id(items, identifier):
    return next((i for i in items if i.get('AXUniqueId') == identifier), None)


def home_ready():
    return ui.wait(
        lambda items: items if any(i.get('AXLabel') == avatar_label for i in items) and find_id(items, 'home-tab-today') else None,
        'Missing workspace avatar',
    )


def assert_bottom_tabs(items, selected_id):
    expected = {
        'home-tab-chats': catalog.text('home.tab.chats'),
        'home-tab-today': catalog.text('today.title'),
        'home-tab-schedules': catalog.text('schedules.title'),
        'home-tab-settings': catalog.text('tabs.settings'),
    }
    for tab_id, label in expected.items():
        tab = find_id(items, tab_id)
        assert tab, f'Missing {tab_id}'
        assert tab.get('AXLabel') == label, (tab_id, tab.get('AXLabel'), label)
        assert (tab.get('AXValue') == 1) == (tab_id == selected_id), (tab_id, selected_id, tab)
        children = tab.get('children') or []
        assert not any(c.get('type') == 'StaticText' for c in children), (tab_id, children)


items = home_ready()
assert_bottom_tabs(items, 'home-tab-chats')
today_tab = find_id(items, 'home-tab-today')
assert not find_id(items, 'home-today-button'), 'Today button must not appear in top bar'
assert not find_id(items, 'OverflowBarButtonItem'), 'Home navigation bar overflowed'

ui.tap_frame(today_tab['frame'])
today_items = ui.wait(
    lambda items: items if find_id(items, 'today-stream-page') and find_id(items, 'home-tab-settings') else None,
    'Missing today-stream-page',
)
assert_bottom_tabs(today_items, 'home-tab-today')
ui.tap_frame(find_id(today_items, 'home-tab-settings')['frame'])
ui.element('account')
subprocess.run(['xcrun', 'simctl', 'openurl', ui.udid, 'lody:///debug'], check=True, timeout=30)
ui.element('permission-native-preview')
debug_items = ui.capture('debug', reuse_state=True)
assert not find_id(debug_items, 'account')
# Separate HID down/up events on BackButton can cross the long-press threshold
# on a busy CI Simulator and open the back-history menu instead of popping.
back_button = find_id(debug_items, 'BackButton')
assert back_button, 'Missing BackButton'
ui.tap_frame(back_button['frame'], post_delay='1', tap_style='simulator')
ui.element('account')
settings_items = ui.capture('settings', reuse_state=True)
assert not find_id(settings_items, 'permission-native-preview')

preferences = find_id(settings_items, 'preferences')
general = find_id(settings_items, 'workspace-general')
agent = find_id(settings_items, 'remote-agent')
assert preferences and general and agent, (preferences, general, agent)
assert preferences['AXLabel'] == catalog.text('settings.preferences.title'), preferences
assert general['AXLabel'] == catalog.text('settings.workspace.general'), general
assert abs(preferences['frame']['height'] - agent['frame']['height']) < 1, (preferences, agent)
assert abs(general['frame']['height'] - agent['frame']['height']) < 1, (general, agent)
ui.tap_frame(preferences['frame'])
ui.element('app-icon')
pref_items = ui.capture('preferences', reuse_state=True)
pref_back = next(
    (i for i in pref_items if i.get('AXLabel') == catalog.text('common.back') or i.get('AXUniqueId') == 'BackButton'),
    None,
)
assert pref_back, 'Missing back button on Preferences'
ui.tap_frame(pref_back['frame'], tap_style='simulator')
settings_back = ui.wait(
    lambda items: items if find_id(items, 'account') and find_id(items, 'home-tab-chats') else None,
    'Missing account',
)
ui.tap_frame(find_id(settings_back, 'home-tab-chats')['frame'])
home_ready()
closed_items = ui.capture('settings-closed', reuse_state=True)
assert find_id(closed_items, 'home-tab-today'), 'Missing home-tab-today'
assert not find_id(closed_items, 'OverflowBarButtonItem'), 'Home navigation bar overflowed'

print('PASS: Home switches to Settings, enters Debug and Preferences, and returns to Chats.')
