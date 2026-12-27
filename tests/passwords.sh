#!/bin/zsh
# Tests that Apple Passwords attaches cleanly in an isolated world alongside Passkeys,
# without enabling Runtime.enable or leaking globals to page JavaScript.
set -uo pipefail
cd "${0:A:h}/.."
scripts/test-copy || exit 1
source scripts/test-env
rm -f $RADIANPATCH_HOME/safe-mode.plist
defaults write $RADIANTWEAKS_DOMAIN applePasswords -bool YES
defaults write $RADIANTWEAKS_DOMAIN passkeys -bool YES

python3 -I - $RADIANPATCH_APP $test/passwords.log <<'P'
import http.server, subprocess, sys, threading

page = b'''<!doctype html><title>Login</title>
<form id="f" action="/done" method="POST">
  <input id="u" name="username" autocomplete="username" value="alice@example.com">
  <input id="p" type="password" name="password" autocomplete="new-password" value="TestPass-123456">
  <button id="b" type="submit">Create Account</button>
</form>
<script>
const say = (text) => fetch('/say', { method: 'POST', body: text, keepalive: true });
addEventListener('load', async () => {
  // Verify Runtime.enable is NOT active.
  let reads = 0;
  console.debug(Object.defineProperty(new Error(), 'name', { get() { reads++; return 'Error'; } }));
  await say('hidden ' + (reads > 1 ? 'detected' : 'ok'));
  // Verify isolated world does NOT leak globals into the page's main world.
  await say('isolated ' + ('__rtPasswordsLoaded' in globalThis ? 'leaked' : 'ok'));
  // Focus the login field to exercise inline offer handling.
  document.getElementById('u').focus();
  setTimeout(async () => {
    await say('done ok');
  }, 800);
});
</script>'''

said, done = {}, threading.Event()
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def answer(self, body=b''):
        self.send_response(200); self.send_header('Content-Type', 'text/html'); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self): self.answer(page)
    def do_POST(self):
        name, _, result = self.rfile.read(int(self.headers['Content-Length'])).decode().partition(' ')
        said[name] = result; self.answer()
        if name == 'done': done.set()

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
app = sys.argv[1]
radian = subprocess.Popen([app + '/Contents/MacOS/Radian', '--isolated-profile'], stdout=open(sys.argv[2], 'w'), stderr=subprocess.STDOUT)
print(radian.pid, file=open(sys.argv[2] + '.pid', 'w'))
done.wait(4)
subprocess.run(['open', '-a', app, f'http://localhost:{server.server_port}/login'])
done.wait(20)
failed = 0
for name, title in {
    'hidden': "a page can't tell that Radian listens to it",
    'isolated': "Apple Passwords script stays in an isolated world",
    'done': "login page runs cleanly with Apple Passwords and Passkeys both on",
}.items():
    result = said.get(name, 'no answer')
    print(f'✓ {title}' if result == 'ok' else f'✗ {title}: {result}')
    failed |= result != 'ok'
sys.exit(failed)
P
failed=$?
close_copy $(<$test/passwords.log.pid); rm -f $test/passwords.log.pid
defaults delete $RADIANTWEAKS_DOMAIN applePasswords
defaults delete $RADIANTWEAKS_DOMAIN passkeys
exit $failed
