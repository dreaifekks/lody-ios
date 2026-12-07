"""Native sign-in follows web /login, remains cancellable, shows errors, and closes only after account success."""
import math
import sys
from driver import UI
import catalog

ui = UI(sys.argv[1], sys.argv[2])
providers = ('auth.native.github', 'auth.native.google', 'auth-apple', 'auth.native.discord')
provider_ids = providers + ('auth-email-entry',)


def find_id(items, identifier):
    return next((i for i in items if i.get('AXUniqueId') == identifier), None)


def assert_legal_visible(items):
    page = find_id(items, 'onboarding-sheet')['frame']
    legal = find_id(items, 'auth-legal')['frame']
    assert legal['y'] >= page['y'], legal
    assert legal['y'] + legal['height'] <= page['y'] + page['height'] - 34, (page, legal)


login_items = ui.wait(
    lambda items: items if all(find_id(items, identifier) for identifier in provider_ids + ('onboarding-sheet', 'auth-legal')) else None,
    'Missing initial login controls',
)
frames = [find_id(login_items, identifier)['frame'] for identifier in provider_ids]
for identifier, frame in zip(provider_ids, frames):
    assert frame['height'] >= 44, (identifier, frame)
# Web order: one equal-width group of providers, then the email entry below it.
assert all(a['y'] < b['y'] for a, b in zip(frames, frames[1:])), frames
assert len({round(frame['width']) for frame in frames}) == 1, frames
assert any(item.get('AXLabel') == catalog.text('auth.login.title') for item in login_items), 'Missing web sign-in title'
assert not find_id(login_items, 'onboarding-code')
assert_legal_visible(login_items)
ui.capture('native-login', reuse_state=True)
# The email view slides in with the form; Back returns to the providers.
ui.tap_frame(find_id(login_items, 'auth-email-entry')['frame'])
email_ids = ('auth.native.email', 'auth.native.password', 'auth-email-submit', 'auth-registration-toggle')
email_items = ui.wait(
    lambda items: items if all(find_id(items, identifier) for identifier in email_ids) else None,
    'Missing email form controls',
)
for identifier in email_ids:
    control = find_id(email_items, identifier)
    assert control['frame']['height'] >= 44, (identifier, control['frame'])
ui.capture('email-keyboard', reuse_state=True)
# Use the page's native interactive keyboard dismissal, not fixture-only state.
ui.axe('drag', '--start-x', '380', '--start-y', '300', '--end-x', '380', '--end-y', '800', '--duration', '.6')
dismissed_items = ui.wait(
    lambda items: items if not any(item.get('type') == 'Keyboard' for item in items) and find_id(items, 'auth-legal') else None,
    'Keyboard did not dismiss',
)
assert_legal_visible(dismissed_items)
ui.capture('email', reuse_state=True)
ui.tap_frame(find_id(dismissed_items, 'auth-registration-toggle')['frame'])
create_items = ui.wait(
    lambda items: items if find_id(items, 'auth.native.name') and find_id(items, 'auth-legal') and find_id(items, 'auth-email-back') else None,
    'Missing auth.native.name',
)
assert_legal_visible(create_items)
ui.capture('create-account', reuse_state=True)
ui.tap_frame(find_id(create_items, 'auth-email-back')['frame'], tap_style='simulator')
returned_items = ui.wait(
    lambda items: items if all(find_id(items, identifier) for identifier in provider_ids) else None,
    'Missing provider controls',
)
# Preview uses the production page with a deterministic service, no provider/network.
resting = {i['AXUniqueId']: i['frame'] for i in returned_items if i.get('AXUniqueId') in provider_ids}
assert resting.keys() == set(provider_ids), ('Missing provider controls', resting)
ui.tap_frame(resting['auth.native.google'])
waiting = ui.wait(
    lambda items: items if any(item.get('AXUniqueId') == 'auth.native.google' and item.get('AXLabel') == catalog.text('auth.login.loading') for item in items) else None,
    'Provider did not show its waiting title',
)
ui.capture('waiting', reuse_state=True)
assert not find_id(waiting, 'auth-cancel'), 'Provider sign-in shows its own cancel; the page adds none'
waiting_frames = {i['AXUniqueId']: i['frame'] for i in waiting if i.get('AXUniqueId') in resting}
assert waiting_frames.keys() == resting.keys(), ('Missing provider controls while waiting', waiting_frames)
# AX may serialize the same frame with different trailing floating-point digits.
shifted = {identifier: frame for identifier, frame in waiting_frames.items()
           if any(not math.isclose(frame[key], value, rel_tol=0, abs_tol=1e-6)
                  for key, value in resting[identifier].items())}
assert not shifted, ('Provider panel moved while waiting', shifted, resting)
error_items = ui.wait(
    lambda items: items if any(item.get('AXLabel') == catalog.text('auth.error.cancelledSignIn') for item in items) else None,
    'Missing cancellation error',
)
ui.capture('error', reuse_state=True)
ui.tap_frame(find_id(error_items, 'auth.native.google')['frame'])
ui.wait(lambda items: not any(item.get('AXUniqueId') == 'onboarding-sheet' for item in items), 'Login did not close after account success')
ui.capture('closed', reuse_state=True)
print('Native sign-in matches the web layout, switches to email and supports cancellation, error recovery and account-owned completion.')
