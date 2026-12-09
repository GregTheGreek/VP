import copy
import json
import os
import pathlib
import subprocess
import time
import urllib.request

root = pathlib.Path('.state/usage').resolve()
root.mkdir(parents=True, exist_ok=True)
log = root / 'audit.log'
token = 'fixture-owner-usage'
(root / 'ui-token').write_text(token)
(root / 'ui-token').chmod(0o600)
vp = str(pathlib.Path('../target/release/vp').resolve())
env = dict(os.environ, VP_STATE=str(root), VP_OUT=str(root / 'proxy.yaml'), VP_NO_RELOAD='1', VP_AUDIT_LOG=str(log), VP_MGMT='127.0.0.1:1', VP_OP=str(pathlib.Path('fakes/fake-op').resolve()), VP_OP_VAULT='fixture-mock')
env.pop('OP_SERVICE_ACCOUNT_TOKEN', None)
day = int(time.time()) // 86400 * 86400
process = None


def record(machine, transforms, at=day):
    return dict(time=time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(at)), msg='request', audit=dict(method='POST', host='httpbin.org', path='/fixture', remote_addr='127.0.0.1:1234', status_code=200), request_transforms=([dict(name='allowlist', annotations=dict(client=machine))] if machine else []) + transforms)


def secrets(**annotations):
    return dict(name='secrets', annotations=annotations)


def swapped(*ids):
    return secrets(swapped=[dict(id=id) for id in ids])


def encoded(rows):
    return ''.join(json.dumps(r, separators=(',', ':')) + '\n' for r in rows)


def api(path='/api/audit'):
    request = urllib.request.Request('http://127.0.0.1:19095' + path, headers={'Authorization': 'Bearer ' + token})
    with urllib.request.urlopen(request, timeout=60) as response:
        return json.load(response)


def start():
    global process
    process = subprocess.Popen([vp, 'serve', '--interval', '3600', '--ui', '127.0.0.1:19095'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(100):
        try:
            return api()
        except OSError:
            if process.poll() is not None:
                raise RuntimeError('isolated owner UI stopped')
            time.sleep(.1)
    raise RuntimeError('isolated owner UI did not start')


def stop():
    if process and process.poll() is None:
        process.terminate()
        process.wait(timeout=10)


def totals(usage, field, key):
    rows = [r for r in usage[field] if r['machine' if field == 'machines' else 'grant'] == key]
    return [sum(r[k] for r in rows) for k in ['requests', 'swapped', 'rejected', 'outside_rules']]


def check(label, condition):
    if not condition:
        raise AssertionError(label)
    print('PASS  ui usage: ' + label, flush=True)


try:
    multi = record('alpha', [swapped('grant-a', 'grant-a', 'grant-b'), dict(name='aws_auth', annotations=dict(id='grant-a'))])
    rejected = record('alpha', [dict(name='deny_tokens', annotations=dict(token_id='grant-a', reason='rate_limited')), secrets(rejected_id='grant-a', reject_reason='rate_limited')])
    outside = record('alpha', [dict(name='deny_tokens', annotations=dict(token_id='grant-a', reason='outside_rules')), secrets(unmatched=['grant-a'])])
    earlier = record('beta', [swapped('grant-b')], day - 1)
    boundary = record('alpha', [swapped('grant-c')], day - 6 * 86400)
    omitted = record('alpha', [swapped('grant-c')], day - 6 * 86400 - 1)
    base = [multi, copy.deepcopy(multi), rejected, outside, record('beta', [secrets(unmatched=['grant-b'])]), earlier, boundary, omitted, record('', [swapped('grant-a')]), record('alpha', [])]
    log.write_text(encoded(base))
    snapshot = start()
    u = snapshot['usage']
    check('one request across repeated and multiple transforms counts once per machine and grant', totals(u, 'machines', 'alpha') == [5, 3, 1, 1] and totals(u, 'grants', 'grant-b') == [4, 3, 0, 1])
    check('outside-rule forms deduplicate and are not included in other rejections', totals(u, 'grants', 'grant-a') == [5, 3, 1, 1])
    check('historical attribution never guesses a machine from its current address', totals(u, 'machines', 'unattributed') == [1, 1, 0, 0])
    check('UTC seven-day start is inclusive, older history excluded and yesterday separate', totals(u, 'grants', 'grant-c') == [1, 1, 0, 0] and len({r['hour'] for r in u['machines'] if r['machine'] == 'beta'}) == 2)
    check('missing proxy allowances are unknown, not zero', api('/api/state')['budgets'] is None)
    stop()
    check('restart reconstructs the same retained totals without replay', start()['usage']['machines'] == u['machines'])
    stop()
    log.rename(root / 'audit.log.2')
    with (root / 'audit.log.1').open('w') as padding:
        for _ in range(1041):
            padding.write('{"msg":"request",' + ' ' * 65535 + '\n')
        padding.write('not-a-request\n')
    log.write_text(encoded([multi] * 3001))
    large = start()
    check('all retained files beyond 64 MiB and the newest 2000 timeline rows are aggregated', sum(p.stat().st_size for p in root.glob('audit.log*')) > 64 * 1024 * 1024 and len(large['rows']) == 2000 and totals(large['usage'], 'machines', 'alpha') == [3006, 3004, 1, 1])
    check('malformed request records expose incomplete coverage; non-request lines are ignored', large['usage']['skipped'] == 1041)
    os.link(log, root / 'audit.log.3')
    check('a repeated inode is read once during snapshot opening', api()['usage']['machines'] == large['usage']['machines'])
    (root / 'audit.log.3').unlink()
    partial = json.dumps(record('beta', [swapped('grant-b')]), separators=(',', ':'))
    with log.open('a') as output:
        output.write(partial)
    unfinished = api()['usage']
    check('partial record is deferred, never counted early', unfinished['partial'] == 1 and totals(unfinished, 'machines', 'beta') == [2, 1, 0, 1])
    with log.open('a') as output:
        output.write('\n')
    complete = api()['usage']
    check('completed record appears exactly once on the next snapshot', complete['partial'] == 0 and totals(complete, 'machines', 'beta') == [3, 2, 0, 1])
    log.rename(root / 'audit.log.4')
    log.touch()
    check('rotation preserves totals without a persistent replay cursor', api()['usage']['machines'] == complete['machines'])
    (root / 'audit.log.2').unlink()
    pruned = api()['usage']
    check('pruning removes old retained counts instead of implying all-time persistence', totals(pruned, 'machines', 'alpha') == [3001, 3001, 0, 0])
    for p in root.glob('audit.log*'):
        p.unlink()
    check('missing history is unavailable rather than a zero total', api()['usage']['available'] is False)
    log.touch()
    check('an empty retained log is available with no invented requests', api()['usage']['available'] is True and api()['usage']['machines'] == [])
finally:
    stop()
