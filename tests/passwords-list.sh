#!/bin/zsh
# Unlocks Apple Passwords in the test copy of Radian and fills logins from its list, with tests/passwords-helper.swift
# instead of macOS's helper. Run by make test.
set -uo pipefail
cd "${0:A:h}/.."
scripts/test-copy || exit 1
python3 -I - $PWD <<'P'
import http.server, json, os, re, subprocess, sys, threading
from urllib.parse import urlsplit

style = b'<!doctype html><meta charset=utf-8><style>body { margin: 0 } input, iframe { display: block; box-sizing: border-box; width: 100%; height: 120px; border: 1px solid } iframe { height: 240px }</style>'
# Says what's in its fields each time that changes.
script = b'''<script>
let last;
setInterval(() => {
  const now = JSON.stringify(Object.fromEntries([...document.querySelectorAll('input')].map((i) => [i.id, i.value])));
  if (now !== last) fetch(location.pathname, { method: 'POST', body: last = now });
}, 100);
</script>'''
login = style + b'<title>Login</title><form action="/sent"><input id=user autocomplete=username><input id=password type=password></form>'
pages = {
    '/login': login + b'<iframe src="/frame"></iframe>' + script,
    '/slow': login + script,
    '/frame': style + b'<input id=code autocomplete=one-time-code><input id=new type=password autocomplete=new-password>' + script,
}
said = {}
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def answer(self, body=b''):
        self.send_response(200); self.send_header('Content-Type', 'text/html'); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        path = urlsplit(self.path).path
        if path == '/sent': said['sent'] = True
        self.answer(pages.get(path, b''))
    def do_POST(self):
        said.setdefault(self.path, []).append(json.loads(self.rfile.read(int(self.headers['Content-Length'])))); self.answer()

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
site, down, enter = f'http://localhost:{server.server_port}', '\uf701', '\r'
user, code, new = 'click:700,110', 'click:700,350', 'click:700,470'
steps = [
    f'open:{site}/login', 'wait:2', user, 'wait:1', 'popup-click:60,20', 'wait:2', 'popup-type:123456', 'wait:2',
    'page-type:bo', 'wait:1', f'page-type:{down}{enter}', 'wait:1',
    code, 'wait:1', f'page-type:{enter}', 'wait:1',
    new, 'wait:1', f'page-type:{enter}', 'wait:1',
    # Macs ask for Touch ID here. Typing in the meantime has to win.
    f'open:{site}/slow', 'wait:2', user, 'wait:1', 'page-type:slow', 'wait:1', f'page-type:{enter}', 'wait:1', 'page-type:er', 'wait:4',
    f'open:{site}/slow?again', 'wait:2', user, 'wait:1',
]
domain = 'com.radiantweaks.test'
subprocess.run(['defaults', 'write', domain, 'applePasswords', '-bool', 'YES'])
ran = subprocess.run([sys.argv[1] + '/scripts/inspect', 'passwords-list', *steps], stdout=subprocess.PIPE, text=True,
    env={**os.environ, 'KEEP': '1', 'RADIAN_PASSWORDS_HELPER': sys.argv[1] + '/build/passwords-helper'})
subprocess.run(['defaults', 'delete', domain, 'applePasswords'])

# Where the windows are at the end, with the list open below the first field.
places = {name: [float(n) for n in re.findall(r'[-\d.]+', place)] for name, place in re.findall(r"^WINDOW \d+ \S*?(SwitchTrackingWindow|SuggestionPanel) '.*' (.*)$", open(sys.argv[1] + '/build/test/passwords-list.txt').read(), re.M)}
top = lambda name: places[name][1] + places[name][3]
gap = top('SwitchTrackingWindow') - top('SuggestionPanel') - 52 - 120 if len(places) == 2 else None  # the toolbar and the field

slow = [each for each in said.get('/slow', []) if each['user']]
end = {path: said.get(path, [{}])[-1] for path in pages}
bobby, made = 'bobby@example.com', end['/frame'].get('new') or ''
failed = ran.returncode
if failed: print(ran.stdout.strip())
for title, ok in {
    'the list is right below its field': gap is not None and 0 <= gap <= 8,
    'the second login that matches what was typed is filled': end['/login'] == {'user': bobby, 'password': f'password of {bobby}'},
    "keys for the list don't reach the page": 'sent' not in said,
    'a code is filled in a frame': end['/frame'].get('code') == '246810',
    'a new password is filled in a frame': len(made) >= 15,
    "a login that takes a while doesn't replace what was typed since": slow[-1:] == [{'user': 'slower', 'password': ''}],
}.items():
    print(f"{'✓' if ok else '✗'} {title}")
    failed |= not ok
if failed: print(end, slow, gap)
sys.exit(failed)
P
