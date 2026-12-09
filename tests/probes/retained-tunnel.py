import base64
import http.client
import json
from pathlib import Path
import re
import ssl
import subprocess
import time

vp = str(Path('../target/release/vp').resolve())
address = '127.0.0.3'


def run(*args):
    return subprocess.run([vp, *args], capture_output=True, text=True).stdout


def enroll(output):
    code = re.search(r'vpe_[0-9a-f]+', output).group(0)
    reply = subprocess.run(['curl', '-s', '--interface', address, '-X', 'POST', '-H', 'Authorization: Bearer ' + code,
                            'http://127.0.0.1:9094/v1/enroll'], capture_output=True, text=True).stdout
    return next(line.split('\t')[1] for line in reply.splitlines() if line.startswith('token\t'))


def tunnel(token):
    conn = http.client.HTTPSConnection('127.0.0.1', 8080, timeout=15, source_address=(address, 0),
                                       context=ssl.create_default_context(cafile='.state/ca/ca.crt'))
    auth = base64.b64encode(('vp:' + token).encode()).decode()
    conn.set_tunnel('httpbin.org', 443, {'Proxy-Authorization': 'Basic ' + auth})
    conn.connect()
    return conn


def send(conn, placeholder):
    conn.request('POST', '/anything/openai/v1/chat', headers={'Authorization': 'Bearer ' + placeholder})
    body = json.loads(conn.getresponse().read())
    return body.get('error') or base64.b64decode(base64.b64decode(body['received']['Authorization'])).decode()


run('machine', 'rm', 'smoke-late')
token = enroll(run('machine', 'add', 'smoke-late', address))
early = tunnel(token)
placeholder = run('grant', 'mock-openai-key', '--machine', 'smoke-late', '--host', 'httpbin.org',
                  '--path', '/anything/openai/*').strip().split('=')[1]
time.sleep(2)
first = send(early, placeholder)
token = enroll(run('machine', 'token', 'smoke-late'))
time.sleep(2)
rotated = send(early, placeholder)
fresh = send(tunnel(token), placeholder)
run('revoke', '--machine', 'smoke-late')
run('machine', 'rm', 'smoke-late')
print(first + '|' + rotated + '|' + fresh)
