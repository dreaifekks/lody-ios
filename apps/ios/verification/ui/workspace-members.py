"""Members: unavailable load, self-first roles, expired invitations hidden, role change, removal, invite limit and send, invitation copy/withdraw, Leave."""
import json, sys
from driver import UI
from settings_states import spoken, try_again, unavailable
import catalog

ui = UI(sys.argv[1], sys.argv[2])


def text(key, **values):
    return catalog.text('workspace.members.' + key, **values)


def button(label):
    """The lowest Button with this exact label: sheet and alert actions sit below the list rows."""
    node = ui.wait(lambda items: max((i for i in items if i.get('AXLabel') == label and i.get('type') == 'Button'),
                                     key=lambda i: i['frame']['y'], default=None), f'Missing button {label}')
    frame = node['frame']
    ui.axe('tap', '-x', str(frame['x'] + frame['width'] / 2), '-y', str(frame['y'] + frame['height'] / 2), '--post-delay', '.6')


def tap(identifier):
    ui.element(identifier)
    ui.axe('tap', '--id', identifier, '--post-delay', '.6')


def present(identifier):
    return any(i.get('AXUniqueId') == identifier for i in ui.state())


def gone(identifier, message):
    ui.wait(lambda items: not any(i.get('AXUniqueId') == identifier for i in items), message)


unavailable(ui, 'workspace.members.unavailable')
ui.capture('members-unavailable')
try_again(ui)

me, owner, linus = ui.element('member:m-me'), ui.element('member:m-owner'), ui.element('member:m-linus')
assert me['frame']['y'] < owner['frame']['y'] < linus['frame']['y'], 'The signed-in member is not listed first'
assert f"({text('you')})" in spoken(me), spoken(me)
assert text('role.owner') in spoken(owner) and text('role.admin') in spoken(me)
ui.element('invitation:inv-1')
assert not present('invitation:inv-old'), 'An expired invitation is still listed'
ui.element('leave')
ui.capture('members-list')

# The owner is never manageable, so tapping it offers nothing.
tap('member:m-owner')
assert not any(i.get('AXLabel') == text('remove') for i in ui.state()), 'Owner row offered removal'

tap('member:m-linus')
ui.capture('member-actions')
button(text('role.admin'))
ui.wait(lambda items: any(i.get('AXUniqueId') == 'member:m-linus' and text('role.admin') in spoken(i) for i in items),
        'Role change did not read back')
ui.capture('member-promoted')

tap('member:m-linus')
button(text('remove'))
ui.wait(lambda items: any(text('removeMessage') in spoken(i) for i in items), 'Missing removal confirmation')
ui.capture('member-remove-confirm')
button(text('remove'))
gone('member:m-linus', 'Removed member is still listed')

button(text('invite'))
ui.element('invite-email')
ui.type_into('invite-email', 'limit@example.com')
button(text('inviteAction'))
ui.wait(lambda items: any(i.get('AXLabel') == text('limitTitle') for i in items), 'Missing member limit alert')
ui.capture('invite-limit')
button(catalog.text('common.ok'))
tap('invite-email')
ui.axe('tap', '--label', catalog.system('clear'), '--post-delay', '.3')
ui.type_into('invite-email', 'sam@example.com')
ui.capture('invite-form')
button(text('inviteAction'))
ui.wait(lambda items: any((i.get('AXUniqueId') or '').startswith('invitation:') and 'sam@example.com' in spoken(i) for i in items),
        'New invitation not listed')
ui.capture('invited')

tap('invitation:inv-1')
button(text('copyLink'))
ui.wait(lambda items: any(text('linkCopied') in spoken(i) for i in items), 'Copy link gave no confirmation')
tap('invitation:inv-1')
button(text('withdraw'))
gone('invitation:inv-1', 'Withdrawn invitation is still listed')
ui.capture('invitation-withdrawn')

tap('leave')
ui.wait(lambda items: any(text('leaveMessage', workspace='Fixture Team') in spoken(i) for i in items), 'Missing leave confirmation')
ui.capture('leave-confirm')
button(text('leaveConfirm'))
ui.wait(lambda items: any(text('left') in spoken(i) for i in items), 'Leave gave no confirmation')
print(json.dumps({'selfFirst': True, 'expiredHidden': True, 'ownerLocked': True, 'roleReadback': True, 'removal': True,
                  'inviteLimit': True, 'invite': True, 'copyLink': True, 'withdraw': True, 'leave': True}))
