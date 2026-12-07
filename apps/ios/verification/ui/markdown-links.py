"""Inline-code public URLs render with link highlight, keep long-press selection, route PR URLs natively, and skip loopback."""
import subprocess
import sys
import time
from driver import UI
import catalog

ui = UI(sys.argv[1], sys.argv[2])

copy_label = catalog.system('copy')
quote_label = catalog.text('native.chat.quote.action')


def answer_cell(items=None):
    return next(
        (item for item in (items or ui.state())
         if 'https://example.com/docs' in str(item.get('AXLabel') or '') and item.get('frame')),
        None,
    )


cell = ui.wait(answer_cell, 'Markdown links answer row did not appear', timeout=20)
expected_actions = [
    'https://example.com/docs',
    'https://github.com/LodyAI/lody-ios/pull/42',
    'https://example.com/a',
    'Admin',
]
assert cell.get('custom_actions') == expected_actions, (
    f"Unexpected VoiceOver actions: {cell.get('custom_actions')!r} != {expected_actions!r}"
)
ui.capture('markdown-links')

frame = cell['frame']
# Measured against the 5-paragraph fixture in SessionPreviewController (`markdown-links`):
# paragraph 0 (`https://example.com/docs`, 1 line), paragraph 1 (GitHub PR URL, wraps to 2 lines),
# paragraph 2 (loopback + command inline code, wraps to 2 lines).
docs_y = frame['y'] + 12
pr_y = frame['y'] + 46
loopback_y = frame['y'] + 102

# Long-press on a word inside linked inline code (`example.com` in `https://example.com/docs`)
# keeps Litext selection + Copy/Quote instead of opening the link.
for _ in range(3):
    seeded = subprocess.run(
        ['xcrun', 'simctl', 'pbcopy', ui.udid],
        input='selection sentinel',
        text=True,
        capture_output=True,
        timeout=15,
    )
    if seeded.returncode == 0:
        break
    time.sleep(1)
press_x = frame['x'] + 128
ui.axe('touch', '-x', str(press_x), '-y', str(docs_y), '--down')
try:
    time.sleep(.8)
    ui.screenshot('inline-code-loupe')
finally:
    ui.axe('touch', '-x', str(press_x), '-y', str(docs_y), '--up')

copy_action = ui.wait(
    lambda items: next(
        (item for item in items
         if (item.get('AXLabel') or '').casefold() == copy_label.casefold()
         and item.get('type') == 'GenericElement' and item.get('frame')),
        None,
    ),
    'Long press on linked inline code did not open Copy menu',
)
assert any((item.get('AXLabel') or '').casefold() == quote_label.casefold() for item in ui.state()), (
    'Long press on linked inline code missing Quote action'
)
ui.capture('inline-code-selection')
ui.tap_frame(copy_action['frame'], post_delay='.4')
copied = ui.wait(
    lambda _: (
        val if (val := subprocess.check_output(['xcrun', 'simctl', 'pbpaste', ui.udid], text=True, timeout=15).strip())
        and val != 'selection sentinel' else None
    ),
    'Copy from linked inline code did not reach clipboard',
    timeout=8,
)
assert copied == 'example.com', repr(copied)

# Clear selection by tapping whitespace below the rendered paragraphs.
ui.axe('tap', '-x', str(frame['x'] + 20), '-y', str(frame['y'] + frame['height'] + 60), '--post-delay', '.4')

# Tapping inline-code GitHub PR URL opens the native PR sheet offline.
ui.axe('tap', '-x', str(frame['x'] + 100), '-y', str(pr_y), '--post-delay', '.8')
ui.element('pr-title')
ui.capture('inline-code-pr-sheet')

# Dismiss the modal PR sheet by tapping the dimmed backdrop above it and verify it closes.
ui.axe('tap', '-x', '200', '-y', '160', '--post-delay', '.6')
ui.wait(
    lambda items: not any(item.get('AXUniqueId') == 'pr-title' for item in items),
    'PR sheet did not dismiss',
)
ui.wait(answer_cell, 'Did not return to conversation after closing PR sheet')

# Tapping loopback inline code (`http://localhost:3000/api`) stays on the conversation with no route triggered.
ui.axe('tap', '-x', str(frame['x'] + 80), '-y', str(loopback_y), '--post-delay', '.5')
assert answer_cell() is not None, 'Loopback inline code unexpectedly navigated away'
assert not any(item.get('AXUniqueId') == 'pr-title' for item in ui.state()), 'Loopback inline code opened PR sheet'
print('PASS: inline-code URL links, VoiceOver actions, Litext long-press selection, native PR routing, and loopback skip')
