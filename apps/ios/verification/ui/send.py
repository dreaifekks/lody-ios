"""Immediate offline media/text, retained failure, explicit retry and history reconciliation."""
import os
import sys
from driver import UI
import catalog
from send_motion import ThrowTrace
ui = UI(*sys.argv[1:])
trace = ThrowTrace(ui)


def find_id(items, identifier):
    return next((i for i in items if i.get('AXUniqueId') == identifier), None)


def require_id(items, identifier):
    node = find_id(items, identifier)
    assert node is not None, f'Missing {identifier}'
    return node


def tap_control(items, identifier, post_delay='.2'):
    ui.tap_frame(require_id(items, identifier)['frame'], post_delay=post_delay, tap_style='simulator')


def wait_label(label, message, timeout=30):
    return ui.wait(lambda items: items if any(i.get('AXLabel') == label for i in items) else None, message, timeout=timeout)


def failure_alert():
    def visible(items):
        if any(i.get('AXLabel') == catalog.text('send.alert.title') for i in items):
            ok = next((i for i in items if i.get('type') == 'Button' and i.get('AXLabel') == catalog.system('ok')), None)
            if ok is not None:
                return (ok, items)
        return None
    return ui.wait(visible, 'Failure alert is missing its OK button')


def pending_action(key, items=None):
    delivery = find_id(items, 'stale-pending:delivery') if items is not None else None
    if delivery is not None:
        ui.tap_frame(delivery['frame'])
    else:
        ui.axe('tap', '--id', 'stale-pending:delivery')
    label = catalog.text(key)
    return ui.wait(lambda current: next((i for i in current if i.get('type') == 'Button' and i.get('AXLabel') == label), None),
                   'Pending-input action missing: ' + label)


def pending_actions(calls, items=None):
    remove = pending_action('send.forget.action', items)
    ui.capture('pending-input-actions', reuse_state=True)
    ui.tap_frame(remove['frame'])
    wait_label(f'Calls: {calls} · idle', 'Local removal did not clear the unknown input')
    removed_items = ui.capture('pending-input-removed', reuse_state=True)

    tap_control(removed_items, 'send-toggle-pending')
    unknown_items = wait_label(f'Calls: {calls} · unknown', 'Unknown input did not reset')
    recover = pending_action('send.recover.action', unknown_items)
    ui.tap_frame(recover['frame'])
    accepted_items = wait_label(f'Calls: {calls} · accepted', 'Recovery must confirm delivery without a new send')
    require_id(accepted_items, 'stale-pending:user')
    assert not find_id(accepted_items, 'stale-pending:duration'), 'A delivery ACK must not infer working time'
    input_node = require_id(accepted_items, 'session-input')
    if not input_node.get('AXValue'):
        ui.tap_frame(input_node['frame'])
        ui.type_into('session-input', 'draft for the next turn')
    ui.wait(lambda current: any(i.get('AXUniqueId') == 'session-send' and i.get('enabled') for i in current),
            'A confirmed handoff must unlock the composer')
    confirmed_items = ui.capture('delivery-confirmed-only', reuse_state=True)

    # Reset the fixture without creating a history entry for the later causal-reply check.
    tap_control(confirmed_items, 'send-toggle-pending')
    return wait_label(f'Calls: {calls} · idle', 'Confirmed fixture input did not reset')

if os.environ.get('LODY_UI_PENDING_ONLY') == '1':
    ui.axe('tap', '--id', 'send-toggle-pending')
    initial_items = wait_label('Calls: 0 · unknown', 'Pending-input fixture missing')
    pending_actions(0, initial_items)
    print('PASS: original-input recovery confirms delivery without replay or a working timer; local removal clears it')
    sys.exit(0)

initial_items = ui.wait(
    lambda items: items if find_id(items, 'send-upload-progress') and find_id(items, 'chat-transcript') and find_id(items, 'session-input') else None,
    'Missing initial send fixture elements',
)
progress = require_id(initial_items, 'send-upload-progress')['frame']
viewport = require_id(initial_items, 'chat-transcript')['frame']
assert progress['width'] >= 44 and progress['height'] >= 44, 'Upload progress must retain a 44 pt touch target'
assert progress['x'] + progress['width'] <= viewport['x'] + viewport['width'], 'Upload progress fell outside the screen'
ui.tap_frame(require_id(initial_items, 'session-input')['frame'])
ui.wait(lambda items: next((i for i in items if i.get('AXUniqueId') == 'inputView' and i['frame']['height'] > 200), None),
        'The software keyboard must be ready before typing')
ui.type_into('session-input', 'Offline send with enough text to wrap across multiple lines and keep my attachment')
draft_items = ui.capture('draft')
draft = require_id(draft_items, 'session-input')['AXValue']
ui.tap_frame(require_id(draft_items, 'session-send')['frame'], post_delay='1')
sent_items = ui.wait(
    lambda items: items if any((i.get('AXUniqueId') or '').endswith(':user-text') for i in items) and find_id(items, 'chat-transcript') else None,
    'Offline message missing',
)
# Dismiss the keyboard away from the message that is still moving after Send.
frame = require_id(sent_items, 'chat-transcript')['frame']
ui.axe('tap', '-x', str(frame['x'] + 40), '-y', str(frame['y'] + 20), '--post-delay', '.5')
ui.wait(lambda items: next((i for i in items if (i.get('AXUniqueId') or '').endswith(':delivery')), None), 'Offline delivery missing')
offline_items = ui.capture('offline', reuse_state=True)
timer = next((i for i in offline_items if (i.get('AXUniqueId') or '').endswith(':delivery')), None)
assert timer is not None, 'Offline delivery missing'
assert timer['frame']['y'] >= frame['y'] - 1, 'Collapsed composer scrolled the delivery status above the transcript'
turn = timer['AXUniqueId'].removesuffix(':delivery')
assert timer['AXLabel'] == catalog.text('send.status.awaitingConnection'), 'Unacked send must show its delivery phase below the message'
assert require_id(offline_items, 'send-status')['AXLabel'] == 'Calls: 0 · waiting'
user_text = require_id(offline_items, turn + ':user-text')
assert user_text['AXLabel'] == draft
message = user_text['frame']
assert timer['frame']['y'] >= message['y'] + message['height'] - 1, 'Delivery status must follow the complete user message'
assert not require_id(offline_items, 'session-input').get('AXValue')
require_id(offline_items, turn + ':attachment:fixture-file')

def sending(items):
    return items if any(i.get('AXLabel') == 'Calls: 1 · sending' for i in items) else None

# One physical tap on this row can miss. Use simulator tap and retry once if needed.
tap_control(offline_items, 'send-connect')
try:
    sending_items = ui.wait(sending, 'Connected send did not start', timeout=8)
except AssertionError:
    tap_control(offline_items, 'send-connect')
    sending_items = ui.wait(sending, 'Connected send did not start')
tap_control(sending_items, 'send-fail')
ok, alert_items = failure_alert()
assert any(i.get('AXLabel') == catalog.text('send.error.freeTurnLimit') for i in alert_items), 'Free turn limit explanation missing'
ui.capture('turn-limit-alert', reuse_state=True)
ui.tap_frame(ok['frame'], tap_style='simulator')
ui.element(turn + ':pending')
retained_items = ui.capture('failure-retained', reuse_state=True)
assert not require_id(retained_items, 'session-input').get('AXValue'), 'Failed text jumped back into input'
assert require_id(retained_items, turn + ':user-text')['AXLabel'] == draft
require_id(retained_items, turn + ':attachment:fixture-file')
pending_button = require_id(retained_items, turn + ':pending')
assert pending_button['AXLabel'] == catalog.text('native.chat.message.retry')
ui.tap_frame(pending_button['frame'])
retry_items = wait_label('Calls: 2 · sending', 'Explicit retry did not start')
tap_control(retry_items, 'send-complete')
wait_label('Calls: 2 · accepted', 'Receipt missing')
waiting_items = ui.capture('waiting-reply', reuse_state=True)
assert require_id(waiting_items, turn + ':duration')['AXLabel'] != catalog.text('native.chat.transcript.status.confirming'), 'Accepted send must start working duration'
tap_control(waiting_items, 'send-reply')
wait_label('Calls: 2 · idle', 'Reply did not reconcile pending')
reconciled_items = ui.capture('reconciled', reuse_state=True)
assert require_id(reconciled_items, turn + ':user-text')['AXLabel'] == draft
require_id(reconciled_items, turn + ':attachment:fixture-file')
ui.tap_frame(require_id(reconciled_items, 'session-input')['frame'])
# AXe `type` emits Shift+digit on this Simulator (2 → @, 3 → #). Use letters only.
ui.type_into('session-input', 'second next draft')
# Let the measured throw settle before driving another input mutation.
ui.axe('tap', '--id', 'session-send', '--post-delay', '1')
third_items = wait_label('Calls: 3 · sending', 'Next send missing')
ui.type_into('session-input', 'third next draft')
tap_control(third_items, 'send-fail')
ok, _ = failure_alert()
ui.tap_frame(ok['frame'], tap_style='simulator')
ui.wait(
    lambda items: any(i.get('AXUniqueId') == 'session-send' and i.get('enabled') for i in items)
    and not any(i.get('AXLabel') == catalog.text('send.alert.title') for i in items),
    'A definite failure must allow a fresh message',
)
preserved_items = ui.capture('new-draft-preserved', reuse_state=True)
assert (require_id(preserved_items, 'session-input').get('AXValue') or '').casefold() == 'third next draft', 'Failure overwrote new input'
send_button = require_id(preserved_items, 'session-send')
assert send_button['enabled'], 'A definite failure must allow a fresh message'
ui.tap_frame(send_button['frame'])
fourth_items = wait_label('Calls: 4 · sending', 'Fresh message after failure did not start')
tap_control(fourth_items, 'send-complete')
wait_label('Calls: 4 · accepted', 'Fresh message was not accepted')
after_failure_items = ui.capture('new-send-after-failure', reuse_state=True)

# A completed Session can retire a published outbox row while the native clear
# token is unchanged after view restoration. The empty pending prop owns this
# transition and must release only that published send.
tap_control(after_failure_items, 'send-toggle-pending')
wait_label('Calls: 4 · idle', 'Accepted fixture did not retire')
tap_control(after_failure_items, 'send-toggle-pending')
wait_label('Calls: 4 · unknown', 'Stale pending fixture did not load')
stale_items = ui.capture('stale-pending', reuse_state=True)
assert not require_id(stale_items, 'session-send')['enabled'], 'A pending send must lock duplicate submission'
tap_control(stale_items, 'send-toggle-pending')
completed_items = wait_label('Calls: 4 · idle', 'Completed fixture did not retire pending state')
send = require_id(completed_items, 'session-send')
assert send['AXLabel'] == catalog.text('native.chat.composer.send'), 'Completed Session left the composer stuck in Loading'
input_node = require_id(completed_items, 'session-input')
if not input_node.get('AXValue'):
    ui.tap_frame(input_node['frame'])
    ui.type_into('session-input', 'after completion')
unlocked_items = ui.capture('completed-unlocked', reuse_state=True)
assert require_id(unlocked_items, 'session-send')['enabled'], 'Completed Session did not accept a new draft'
tap_control(unlocked_items, 'send-toggle-pending')
unknown_items = wait_label('Calls: 4 · unknown', 'Unknown-send fixture did not load')
reset_items = pending_actions(4, unknown_items)
tap_control(reset_items, 'send-toggle-pending')
causal_ready = wait_label('Calls: 4 · unknown', 'Unknown-send fixture did not reset')
ui.tap_frame(require_id(causal_ready, 'session-input')['frame'])
ui.type_into('session-input', 'draft during confirmation')
confirming_items = ui.capture('causal-confirming', reuse_state=True)
confirmation_draft = require_id(confirming_items, 'session-input').get('AXValue') or ''
# AXe can leave Shift active on CI. Verify input separately, then compare the
# exact pre-reply value so this check detects edits as well as a cleared draft.
assert confirmation_draft.casefold() == 'draft during confirmation', 'Confirmation draft input did not arrive'
assert not require_id(confirming_items, 'session-send')['enabled']
tap_control(confirming_items, 'send-reply')
wait_label('Calls: 4 · idle', 'A causally matching reply without its user row did not retire pending state')
ui.wait(lambda items: any(i.get('AXUniqueId') == 'session-send' and i.get('enabled') for i in items), 'A confirmed reply left the next draft locked')
unlocked_causal = ui.capture('causal-unlocked', reuse_state=True)
assert require_id(unlocked_causal, 'session-input').get('AXValue') == confirmation_draft, 'Confirmation changed the next draft'
if not os.environ.get('LODY_UI_NATIVE'):
    trace.verify(2)
print('PASS: offline media/text, retained failure and explicit retry without another throw, history takeover, new draft preserved')
