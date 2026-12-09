import base64
import fcntl
import http.client
import http.server
import json
import os
from pathlib import Path
import select
import signal
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.parse

vp = str(Path('../target/release/vp').resolve())
state = Path('.state')


def tunnel(token, address='127.0.0.1'):
    conn = http.client.HTTPSConnection('127.0.0.1', 8080, timeout=15,
                                       context=ssl.create_default_context(cafile='.state/ca/ca.crt'),
                                       source_address=(address, 0))
    auth = base64.b64encode(('vp:' + token).encode()).decode()
    conn.set_tunnel('httpbin.org', 443, {'Proxy-Authorization': 'Basic ' + auth})
    conn.connect()
    return conn


def send(conn, placeholder, marker):
    conn.request('GET', '/anything/run-identity/' + marker,
                 headers={'Authorization': 'Bearer ' + placeholder, 'X-VP-Run': 'forged-freeform'})
    response = conn.getresponse()
    body = json.loads(response.read())
    return response.status, body


if sys.argv[1:] == ['child']:
    proxy = urllib.parse.urlparse(os.environ['HTTPS_PROXY'])
    credential = urllib.parse.unquote(proxy.password)
    conn = tunnel(credential)
    print(json.dumps({'session': credential.startswith('vpr_'), 'parent_env': bool(os.getenv('VP_TOKEN'))}), flush=True)
    for line in sys.stdin:
        status, body = send(conn, os.environ['RUN_IDENTITY_KEY'], line.strip())
        result = {'status': status, 'placeholder': body.get('headers', {}).get('Authorization') ==
                  'Bearer ' + os.environ['RUN_IDENTITY_KEY']} if status == 200 else {'status': status, 'error': body.get('error')}
        print(json.dumps(result), flush=True)
    conn.close()
    sys.exit(0)


def command(*args, **kwargs):
    return subprocess.check_output([vp, *args], text=True, **kwargs)


def require(label, condition):
    if not condition:
        raise AssertionError(label)
    print('PASS  run identity: ' + label, flush=True)


def api(token, query=''):
    conn = http.client.HTTPConnection('127.0.0.1', 9094, timeout=20)
    conn.request('POST', '/v1/run' + query, headers={'Authorization': 'Bearer ' + token})
    response = conn.getresponse()
    body = response.read().decode()
    status = response.status
    conn.close()
    return status, body


def env_request(token, query):
    conn = http.client.HTTPConnection('127.0.0.1', 9094, timeout=20)
    conn.request('GET', '/v1/env' + query, headers={'Authorization': 'Bearer ' + token, 'Accept': 'application/json'})
    response = conn.getresponse()
    body = response.read().decode()
    conn.close()
    return response.status, body


def issue(token):
    status, body = api(token)
    assert status == 200, (status, body)
    return dict(line.split('\t') for line in body.splitlines())


def rows():
    path = state / 'runs.tsv'
    return [r.split('\t') for r in path.read_text().splitlines()] if path.exists() else []


def audit():
    return [json.loads(line) for line in command('audit', '--json', '--machine', 'run-identity').splitlines()]


def read_child(child):
    if not select.select([child.stdout], [], [], 20)[0]:
        raise AssertionError('vp run child did not answer')
    return json.loads(child.stdout.readline())


renewals = []


class LeaseForwarder(http.server.BaseHTTPRequestHandler):
    def forward(self):
        upstream = http.client.HTTPConnection('127.0.0.1', 9094, timeout=20)
        upstream.request(self.command, self.path, headers={'Authorization': self.headers.get('Authorization', '')})
        response = upstream.getresponse()
        body = response.read()
        if response.status == 200 and self.path == '/v1/run':
            body = body.replace(b'lease\t3600\n', b'lease\t2\n')
        if response.status == 200 and self.path.startswith('/v1/run?action=renew'):
            renewals.append(self.path)
        self.send_response(response.status)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        upstream.close()

    do_GET = forward
    do_POST = forward

    def log_message(self, *_):
        pass


children = []
connections = []
stopped = None
forwarder = http.server.ThreadingHTTPServer(('127.0.0.1', 0), LeaseForwarder)
threading.Thread(target=forwarder.serve_forever, daemon=True).start()
try:
    command('machine', 'add', 'run-identity', '127.0.0.1')
    token_file = (state / 'run-identity.token').resolve()
    command('machine', 'token', 'run-identity', '--write', str(token_file))
    token = token_file.read_text().strip()
    command('grant', 'mock-openai-key', '--machine', 'run-identity', '--var', 'RUN_IDENTITY_KEY',
            '--host', 'httpbin.org', '--path', '/anything/run-identity/*', '--method', 'GET', '--ttl', '1h', '--max-requests', '2')
    placeholder = next(r.split('\t')[1] for r in (state / 'grants.tsv').read_text().splitlines()
                       if r.split('\t')[11] == 'run-identity')
    env = dict(os.environ, VP_TOKEN_FILE=str(token_file),
               VP_BROKER=f'http://127.0.0.1:{forwarder.server_port}')
    env.pop('VP_TOKEN', None)
    schema = state / 'run-identity.schema'
    schema.write_text('RUN_IDENTITY_KEY proxy\n')
    before = {r[0] for r in rows()}
    for _ in range(2):
        child = subprocess.Popen([vp, 'run', '--schema', str(schema), '--', sys.executable,
                                  str(Path(__file__).resolve()), 'child'], env=env,
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        children.append(child)
        hello = read_child(child)
        assert hello == {'session': True, 'parent_env': False}, hello
    ids = {r[0] for r in rows() if r[2] == 'run-identity' and r[0] not in before}
    require('two actual supervised callers receive distinct opaque sessions', len(ids) == 2)
    management_token = (state / 'mgmt-token').read_text().strip()
    management_statuses = []
    for method, auth, payload in [('POST', '', 'clients_sha256: []'),
                                  ('GET', 'Bearer ' + management_token, ''),
                                  ('POST', 'Bearer ' + management_token, 'clients_sha256: [{run: incomplete}]')]:
        management = http.client.HTTPConnection('127.0.0.1', 9092, timeout=10)
        management.request(method, '/v1/clients', body=payload, headers={'Authorization': auth})
        response = management.getresponse()
        response.read()
        management_statuses.append(response.status)
        management.close()
    require('registry updates require operator auth, POST and a valid complete candidate',
            management_statuses == [401, 405, 422])
    for i, child in enumerate(children):
        child.stdin.write(f'actual-{i}\n')
        child.stdin.flush()
        assert read_child(child) == {'status': 200, 'placeholder': True}
    time.sleep(0.5)
    entries = [r for r in audit() if r['event'] == 'swapped' and 'actual-' in r['detail']]
    require('both actual callers are independently attributed, freeform label ignored',
            {r['run'] for r in entries} == ids and len(entries) == 2)
    text_rows = command('audit', '--machine', 'run-identity')
    require('CLI TSV and JSONL both carry verified identities', all(i in text_rows for i in ids))
    owner = (state / 'ui-token').read_text().strip()
    ui = http.client.HTTPConnection('127.0.0.1', 9095, timeout=10)
    ui.request('GET', '/api/audit?machine=run-identity', headers={'Authorization': 'Bearer ' + owner})
    response = ui.getresponse()
    ui_rows = json.loads(response.read())['rows']
    require('owner activity API preserves both identities', ids <= {r['run'] for r in ui_rows})
    ui.close()
    time.sleep(2.5)
    require('actual parents renew the same leases at half-life',
            all(any('id=' + run in path for path in renewals) for run in ids) and
            ids <= {r[0] for r in rows()})
    children[0].stdin.write('budget-shared\n')
    children[0].stdin.flush()
    require('two sessions and their renewals share one grant allowance',
            read_child(children[0]) == {'status': 403, 'error': 'credential_max_requests'})
    for child in children:
        child.stdin.close()
        assert child.wait(timeout=20) == 0
    require('child exit retires both leases', not ids.intersection(r[0] for r in rows()))
    command('grant', 'mock-openai-key', '--machine', 'run-identity', '--var', 'RUN_IDENTITY_KEY',
            '--host', 'httpbin.org', '--path', '/anything/run-identity/*', '--method', 'GET', '--ttl', '1h')
    placeholder = next(r.split('\t')[1] for r in reversed((state / 'grants.tsv').read_text().splitlines())
                       if r.split('\t')[11] == 'run-identity' and r.split('\t')[10] == '0')
    legacy = tunnel(token)
    connections.append(legacy)
    require('existing machine-token clients remain machine-only', send(legacy, placeholder, 'legacy')[0] == 200)
    legacy_wrong = tunnel(token, '127.0.0.2')
    connections.append(legacy_wrong)
    status, body = send(legacy_wrong, placeholder, 'legacy-wrong-address')
    require('legacy machine-only client still gets the inner wrong-address refusal',
            status == 403 and body['error'] == 'credential_wrong_machine')
    time.sleep(0.2)
    require('legacy audit does not invent a run',
            any('legacy' in r['detail'] and r['event'] == 'swapped' and not r['run'] for r in audit()))
    address_token = state / 'run-address-only.token'
    address_token.write_text('')
    with (state / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        with (state / 'machines.tsv').open('a') as machines:
            machines.write('run-address-only\t127.0.0.3\n')
    address_client = http.client.HTTPConnection('127.0.0.1', 9094, timeout=10, source_address=('127.0.0.3', 0))
    address_client.request('GET', '/v1/env')
    response = address_client.getresponse()
    require('legacy address-only machine endpoints still work',
            response.status == 200 and 'machine\trun-address-only' in response.read().decode())
    address_client.close()
    no_token = dict(env, VP_TOKEN_FILE=str(address_token))
    refused = subprocess.run([vp, 'run', '--', 'true'], env=no_token, capture_output=True, text=True)
    require('new address-only runs refuse with enrollment guidance',
            refused.returncode != 0 and 'enroll' in refused.stderr)
    session = issue(token)
    require('a session cannot issue another session', api(session['token'])[0] == 401)
    other_parent = (state / 'machine-token').read_text().strip()
    require('another machine cannot close this run',
            api(other_parent, '?action=close&id=' + session['run'])[0] == 401)
    wrong = http.client.HTTPConnection('127.0.0.1', 8080, timeout=10, source_address=('127.0.0.2', 0))
    connections.append(wrong)
    auth = base64.b64encode(('vp:' + session['token']).encode()).decode()
    wrong.request('CONNECT', 'httpbin.org:443', headers={'Proxy-Authorization': 'Basic ' + auth})
    response = wrong.getresponse()
    body = json.loads(response.read())
    require('copied run credential is refused outside its machine addresses',
            response.status == 403 and body['error'] == 'credential_wrong_machine')
    conn = tunnel(session['token'])
    connections.append(conn)
    assert send(conn, placeholder, 'close-before')[0] == 200
    assert api(token, '?action=close&id=' + session['run'])[0] == 200
    status, body = send(conn, placeholder, 'close-after')
    require('retired session cannot reuse an already-established CONNECT tunnel',
            status == 403 and body['error'] == 'credential_run_ended')
    status, body = send(conn, '', 'close-no-placeholder')
    require('retired CONNECT also refuses requests without a placeholder',
            status == 403 and body['error'] == 'credential_run_ended')
    session = issue(token)
    conn = tunnel(session['token'])
    connections.append(conn)
    assert send(conn, placeholder, 'expiry-before')[0] == 200
    with (state / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        current = rows()
        for row in current:
            if row[0] == session['run']:
                row[4] = str(int(time.time()) + 3)
        (state / 'runs.tsv').write_text(''.join('\t'.join(r) + '\n' for r in current))
    command('apply')
    for proc in Path('/proc').iterdir():
        if not proc.name.isdigit():
            continue
        try:
            args = (proc / 'cmdline').read_bytes().split(b'\0')
            if len(args) > 2 and Path(os.fsdecode(args[0])).name == 'vp' and args[1] == b'serve' and b'127.0.0.1:9094' in args:
                stopped = int(proc.name)
                os.kill(stopped, signal.SIGSTOP)
                break
        except (FileNotFoundError, PermissionError, ProcessLookupError):
            pass
    assert stopped is not None
    time.sleep(4)
    status, body = send(conn, placeholder, 'expiry-after')
    require('proxy expires an old CONNECT while the broker is stopped',
            status == 403 and body['error'] == 'credential_run_expired')
    os.kill(stopped, signal.SIGCONT)
    stopped = None
    require('an expired lease cannot be renewed back into service',
            api(token, '?action=renew&id=' + session['run'])[0] == 401)
    session = issue(token)
    conn = tunnel(session['token'])
    connections.append(conn)
    assert send(conn, placeholder, 'renew-fail-before')[0] == 200
    cut_off = subprocess.Popen([vp, 'serve', '--interval', '3600', '--listen', '127.0.0.1:19096'],
                               env=dict(os.environ, VP_MGMT='127.0.0.1:1'),
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(100):
            try:
                socket.create_connection(('127.0.0.1', 19096), timeout=1).close()
                break
            except OSError:
                time.sleep(0.1)
        failed = http.client.HTTPConnection('127.0.0.1', 19096, timeout=20)
        failed.request('POST', '/v1/run?action=renew&id=' + session['run'], headers={'Authorization': 'Bearer ' + token})
        response = failed.getresponse()
        response.read()
        failed.close()
    finally:
        cut_off.kill()
        cut_off.wait()
    require('a renewal the proxy cannot activate is refused', response.status == 503)
    require('a refused renewal leaves the run renewable until its lease ends',
            api(token, '?action=renew&id=' + session['run'])[0] == 200)
    require('and its established tunnel keeps working', send(conn, placeholder, 'renew-fail-after')[0] == 200)
    api(token, '?action=close&id=' + session['run'])
    session = issue(token)
    conn = tunnel(session['token'])
    connections.append(conn)
    assert send(conn, placeholder, 'rotation-before')[0] == 200
    command('machine', 'token', 'run-identity', '--write', str(token_file))
    status, body = send(conn, placeholder, 'rotation-after')
    require('parent credential rotation invalidates old CONNECT sessions',
            status == 403 and body['error'] == 'credential_run_ended')
    token = token_file.read_text().strip()
    session = issue(token)
    conn = tunnel(session['token'])
    connections.append(conn)
    assert send(conn, placeholder, 'revoke-before')[0] == 200
    grant_id = next(r.split('\t')[0] for r in (state / 'grants.tsv').read_text().splitlines()
                    if r.split('\t')[1] == placeholder)
    command('revoke', grant_id)
    status, body = send(conn, placeholder, 'revoke-after')
    require('machine-scoped grant revoke also stops retained CONNECT use',
            status == 403 and body['error'] == 'credential_revoked')
    command('grant', 'mock-openai-key', '--machine', 'run-identity', '--var', 'RUN_RELEASE_KEY',
            '--mode', 'passthrough', '--ttl', '1h')
    schema.write_text('RUN_RELEASE_KEY passthrough\n')
    real = (state / 'vault' / 'mock-openai-key').read_text().strip()
    require('vp run still hands a schema passthrough value to its child',
            command('run', '--schema', str(schema), '--', 'printenv', 'RUN_RELEASE_KEY', env=env).strip() == real)
    command('grant', 'mock-openai-key', '--machine', 'run-identity', '--var', 'RUN_OUTSIDE_KEY',
            '--mode', 'passthrough', '--ttl', '1h')
    released_before = sum(r['event'] == 'released' for r in audit())
    session = issue(token)
    refusals = []
    for var in ['RUN_OUTSIDE_KEY', 'RUN_RELEASE_KEY', 'RUN_OUTSIDE_KEY,RUN_RELEASE_KEY']:
        status, body = env_request(session['token'], '?release=' + var + '&want=' + var)
        refusals.append((status, 'release_needs_machine_token' in body, real.encode().hex() in body))
    require('a run session token cannot release a passthrough value, outside or inside its schema',
            refusals == [(403, True, False)] * 3 and sum(r['event'] == 'released' for r in audit()) == released_before)
    status, body = env_request(session['token'], '?want=RUN_IDENTITY_KEY')
    require('a run session token still reads its machine environment without releases',
            status == 200 and body.startswith('machine\trun-identity\n') and real.encode().hex() not in body)
    status, body = env_request(token, '?release=RUN_RELEASE_KEY&run=' + 'f' * 16)
    require('a machine token cannot attribute a release to a run it does not hold',
            status == 401 and 'run_expired' in body and sum(r['event'] == 'released' for r in audit()) == released_before)
    api(token, '?action=close&id=' + session['run'])
    releases = [r for r in audit() if r['event'] == 'released']
    require('passthrough release names its authenticated run, not direct upstream use',
            bool(releases) and all(len(r['run']) == 16 for r in releases))
    exports = Path('.state-run-identity-export').resolve()
    command('audit', 'export', env=dict(env, VP_AUDIT_EXPORT_DIR=str(exports)))
    snapshot = max(exports.glob('*.jsonl'), key=lambda path: path.stat().st_mtime_ns)
    exported = [json.loads(line) for line in snapshot.read_text().split('\n') if line]
    require('sanitized exports preserve both actual caller IDs and release identity',
            ids | {r['run'] for r in releases} <= {r['run'] for r in exported})
    command('machine', 'add', 'run-other', '127.0.0.4')
    other_file = state / 'run-other.token'
    command('machine', 'token', 'run-other', '--write', str(other_file))
    other_token = other_file.read_text().strip()
    opened = []
    while True:
        status, body = api(token)
        if status != 200:
            break
        opened.append(dict(line.split('\t') for line in body.splitlines())['run'])
    require('a machine stops at its own session cap', status == 429 and 'on this machine' in body
            and sum(r[2] == 'run-identity' for r in rows()) == 64)
    other = http.client.HTTPConnection('127.0.0.1', 9094, timeout=20, source_address=('127.0.0.4', 0))
    other.request('POST', '/v1/run', headers={'Authorization': 'Bearer ' + other_token})
    response = other.getresponse()
    response.read()
    other.close()
    require('and does not stop another machine from opening a run', response.status == 200)
    for run in opened:
        api(token, '?action=close&id=' + run)
    session = issue(token)
    conn = tunnel(session['token'])
    connections.append(conn)
    assert send(conn, '', 'machine-revoke-before')[0] == 200
    command('revoke', '--machine', 'run-identity')
    status, body = send(conn, '', 'machine-revoke-after')
    require('machine revoke fences an old CONNECT even without a placeholder',
            status == 403 and body['error'] == 'credential_run_ended')
    require('only token hashes are persisted', all('vpr_' not in '\t'.join(r) for r in rows()))
finally:
    forwarder.shutdown()
    forwarder.server_close()
    if stopped:
        os.kill(stopped, signal.SIGCONT)
    for child in children:
        if child.poll() is None:
            child.kill()
        child.wait()
    for conn in connections:
        conn.close()
