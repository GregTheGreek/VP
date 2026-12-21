'use strict';

const $ = (s) => document.querySelector(s);
const KEY = 'vp-owner-token';
const SORT_KEY = 'vp-machine-sort';
const THEME_KEY = 'vp-theme';
let token = '';
let state = null;
let audit = { rows: [], total: 0 };
let op = { connected: false, error: '', fields: [] };
let groupForm = null;
let connectForm = null;
let tailnet = null;
const view = { tab: 'machines', machine: '', menu: '', confirm: '', selected: new Set(), revoking: null, secretRevoke: '', adding: false, installs: {}, ended: false, filter: 'all', fmachine: '', fgrant: '', usageMachine: '', usageGrant: '', usageDays: 1, machineSort: JSON.parse(sessionStorage.getItem(SORT_KEY)) };
let pendingGrant = null;

function el(tag, attrs = {}, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (v === undefined || v === null || v === false) continue;
    if (k === 'class') e.className = v;
    else if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
    else e.setAttribute(k, v === true ? '' : v);
  }
  for (const k of kids.flat(Infinity)) if (k !== null && k !== undefined && k !== false) e.append(k instanceof Node ? k : String(k));
  return e;
}
const dot = (tone) => el('span', { class: 'dot' + (tone ? ' ' + tone : '') });
const pageHead = (title, sub, ...actions) => el('div', { class: 'page-head' },
  el('div', { class: 'titles' }, title, sub ? el('p', { class: 'muted' }, sub) : null),
  el('div', { class: 'actions' }, actions));

async function api(path, init = {}) {
  const headers = { ...(init.headers || {}) };
  if (token) headers.Authorization = 'Bearer ' + token;
  const res = await fetch(path, { ...init, headers });
  const body = await res.json().catch(() => ({}));
  if (res.status === 401) {
    const had = !!token;
    localStorage.removeItem(KEY);
    token = '';
    showLogin(had ? 'That token was not accepted.' : body.error && body.error !== 'owner token required' ? body.error : '');
    throw new Error('unauthorized');
  }
  if (!res.ok) {
    const e = new Error(body.error || res.status + ' ' + res.statusText);
    e.status = res.status;
    throw e;
  }
  return body;
}
const post = (path, params) => api(path, {
  method: 'POST',
  headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
  body: params,
});

const pad = (n) => String(n).padStart(2, '0');
function when(secs) {
  const d = new Date(secs * 1000);
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}
function dur(s) {
  s = Math.max(0, Math.round(s));
  if (s < 60) return 'under a minute';
  if (s < 3600) return Math.floor(s / 60) + ' min';
  if (s < 86400) { const h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60; return h + ' h' + (m && h < 10 ? ' ' + m + ' min' : ''); }
  const d = Math.floor(s / 86400);
  return d + (d === 1 ? ' day' : ' days');
}
const ago = (t) => (state.now - t < 60 ? 'just now' : dur(state.now - t) + ' ago');
const plural = (n, one, many = one + 's') => `${n} ${n === 1 ? one : many}`;
const allGrants = (n) => (n === 1 ? '1 grant' : `all ${n} grants`);

function methodsWords(m) {
  if (m === '*') return 'any method';
  const ms = m.split(',');
  return ms.length === 1 ? ms[0] : ms.slice(0, -1).join(', ') + ' and ' + ms[ms.length - 1];
}
function rulesWords(host, rules) {
  return rules.split('; ').map((r) => {
    const [m, p = '*'] = r.split(' ');
    const paths = p.split(',');
    const where = p === '*' || p === '/*' ? '' : paths.length === 1 ? ' at ' + paths[0] : ` on ${paths.length} paths`;
    return `${methodsWords(m)} to ${host || 'the host you name'}${where}`;
  }).join('; ');
}
function presetOf(g) {
  for (const p of state.providers) {
    if (p.host && p.host !== g.host) continue;
    if (p.rules === g.rules) return [p, false];
    if (p.read_only === g.rules) return [p, true];
  }
  return [null, false];
}
const NAMES = { openai: 'OpenAI', github: 'GitHub', chatgpt: 'ChatGPT' };
const cap = (s) => NAMES[s] || s.charAt(0).toUpperCase() + s.slice(1);
function grantWords(g) {
  if (g.mode === 'passthrough') return 'Real value, handed to vp run';
  const [p, ro] = presetOf(g);
  const label = p ? `${cap(p.name)}${ro ? ' read-only' : ' preset'}: ` : 'Custom: ';
  return label + rulesWords(g.host, g.rules) + (g.rate ? ` · ${g.rate}/min` : '') + (g.max_requests ? ` · ${g.max_requests} requests total` : '');
}
function grantStatus(g) {
  if (g.state === 'revoked') return `Revoked ${ago(g.revoked)}`;
  if (g.state === 'expired') return `Expired ${ago(g.expires)}`;
  return g.expires ? `Expires in ${dur(g.expires - state.now)}` : 'No expiry';
}
function usedWords(g) {
  if (g.used === undefined) return null;
  if (!g.used) return 'Not used yet';
  return (g.mode === 'passthrough' ? 'Released ' : 'Used ') + ago(g.used);
}
function seen(m) {
  if (m.seen === undefined) return null;
  if (m.token === 'revoked') return ['warn', 'Token revoked'];
  if (m.token === 'expired') return ['warn', 'Enrollment code expired — get a new install command'];
  if (m.token === 'invalid') return ['warn', 'Invalid credential — get a new install command'];
  if (m.token === 'pending' || (!m.seen && m.installed === 0 && state.install)) return ['warn', 'Waiting for the installer'];
  if (!m.seen) return [null, 'No requests yet'];
  const s = state.now - m.seen;
  return [s < 600 ? 'ok' : null, (s < 600 ? 'Active ' : 'Last request ') + ago(m.seen), m.seen];
}
const collate = new Intl.Collator(undefined, { numeric: true, sensitivity: 'base' }).compare;
const MACHINE_COLUMNS = [
  { key: 'name', label: 'Machine', first: 'ascending', value: (m) => m.name },
  { key: 'address', label: 'Address', first: 'ascending', value: (m) => m.ips[0] ?? null },
  { key: 'holds', label: 'Holds', first: 'descending', value: (m, holds) => holds },
  { key: 'seen', label: 'Last request', first: 'descending', value: (m) => seen(m)?.[2] ?? null },
];
function sortMachines(ms, holds, sort) {
  const col = MACHINE_COLUMNS.find((c) => c.key === sort?.key);
  if (!col) return ms;
  const dir = sort.dir === 'descending' ? -1 : 1;
  const v = (m) => col.value(m, holds(m));
  return [...ms].sort((a, b) => {
    const x = v(a), y = v(b);
    if ((x === null) !== (y === null)) return x === null ? 1 : -1;
    const by = x === null ? 0 : typeof x === 'number' ? x - y : collate(x, y);
    return dir * by || collate(a.name, b.name);
  });
}
function nextSort(sort, key) {
  const col = MACHINE_COLUMNS.find((c) => c.key === key);
  if (sort?.key !== key) return { key, dir: col.first };
  return sort.dir === col.first ? { key, dir: col.first === 'ascending' ? 'descending' : 'ascending' } : null;
}

let toastTimer;
function toast(msg, opts = {}) {
  const t = $('#toast');
  t.replaceChildren(...[el('span', {}, msg), opts.action ? el('button', { type: 'button', onclick: () => { t.className = ''; opts.action[1](); } }, opts.action[0]) : null].filter(Boolean));
  t.className = 'show' + (opts.bad ? ' bad' : '');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => (t.className = ''), Math.max(5000, msg.length * 60));
}
function report(e) {
  if (e.message !== 'unauthorized') toast(e.message, { bad: true });
}

async function revoke(kind, value, button) {
  button.disabled = true;
  try {
    const q = new URLSearchParams();
    for (const v of [value].flat()) q.append(kind, v);
    const r = await post('/api/revoke', q);
    if (kind === 'machine') {
      toast(`Revoked ${plural(r.revoked, 'grant')} on ${value}. Every placeholder there now fails.`);
    } else if (value.length === 1) {
      const g = state.grants.find((x) => x.id === value[0]);
      toast(`Revoked ${g.secret} on ${g.machine}. Its placeholder now fails with credential_revoked.`,
        { action: ['Grant again…', () => openSheet({ machine: g.machine, secret: 's:' + g.secret })] });
    } else {
      const gs = state.grants.filter((g) => value.includes(g.id));
      const ms = [...new Set(gs.map((g) => g.machine))];
      const ss = [...new Set(gs.map((g) => g.secret))];
      toast(`Revoked ${ms.length > 1 && ss.length === 1 ? ss[0] : plural(r.revoked, 'grant')} on ${ms.length === 1 ? ms[0] : plural(ms.length, 'machine')}. Their placeholders now fail with credential_revoked.`);
    }
    view.confirm = '';
    view.revoking = null;
    view.secretRevoke = '';
    view.selected.clear();
    await load();
  } catch (e) {
    report(e);
    button.disabled = false;
  }
}

function problemOf(x) {
  return x.event.startsWith('rejected') || x.event.startsWith('not-swapped');
}
const groupTitle = (key) => ((state.groups || []).find((g) => g.name === key) || { title: key }).title;
const pendingAsks = () => (state.asks || []).filter((a) => a.status === 'pending');
function askWords(a) {
  if (a.kind === 'group') {
    const g = groupTitle((a.from_grant || '').slice(1));
    return a.status === 'pending' ? `Group ${g} gained ${a.secret}: give it to ${a.machine} as ${a.var}?` : `${a.machine} got ${a.secret} through group ${g}`;
  }
  const what = a.secret ? `${a.secret} (${a.var})` : a.var;
  return a.method ? `${a.machine} asks to use ${what} for ${a.method} ${a.host}${a.path}` : `${a.machine} asks for ${what}${a.host ? ' on ' + a.host : ''}`;
}
function attention() {
  const out = [];
  if (state.setup && state.setup.next) out.push(['warn', `Setup isn't finished: ${STEP_NAMES[state.setup.next].toLowerCase()} is next.`, 'setup']);
  for (const a of pendingAsks()) out.push(['warn', `${askWords(a)} (${ago(a.created)})`, 'ask/' + a.id]);
  const b = state.backup;
  if (b.state === 'failed') out.push(['bad', `Backup failed ${ago(b.finished)}: ${b.error}`, 'broker']);
  else if (b.state === 'stale') out.push(['bad', 'Backups have stopped. Check vp-backup.timer on the broker.', 'broker']);
  else if (b.state === 'off') out.push(['bad', 'Backups are off. A lost disk loses every grant.', 'broker']);
  else if (b.state === 'local') out.push(['warn', 'Backups stay on this broker, so a lost disk loses them too.', 'broker']);
  if (b.key) out.push(['warn', 'The backup key is still on the broker. Save it in your password manager, then delete it.', 'broker']);
  if (b.legacy) out.push(['warn', 'Backups use the old backup key, which a quantum computer could break.', 'broker']);
  const u = state.update;
  if (u && u.newer) out.push(['warn', `vp ${u.version || 'broker-' + u.latest} is out.` + (u.auto ? ' Automatic updates install it within a day.' : ' Install it with vp update on the broker.'), 'broker']);
  if (u && /rolled back|failed/.test(u.result) && state.now - u.at < 7 * 86400) out.push(['bad', `Update: ${u.result}`, 'broker']);
  const h = state.health;
  if (h) {
    if (h.proxy && !h.proxy.ok) out.push(['bad', 'The proxy is not running the latest grants' + (h.proxy.error ? ': ' + h.proxy.error : '.'), 'broker']);
    for (const st of h.stores || []) if (st.error) out.push(['bad', st.name + ': ' + st.error, 'broker']);
    for (const o of h.oauth || []) if (o.error) out.push(['bad', `${o.name}: ${o.error}`, 'secrets']);
    for (const n of h.oauth_waiting || []) out.push(['warn', `${n} waits for its sign-in.`, 'broker']);
  }
  for (const s of state.secrets.filter((s) => s.missing && s.active)) out.push(['bad', `${s.name} is gone from ${s.from || 'its store'}, and ${plural(s.active, 'grant')} still ${s.active === 1 ? 'uses' : 'use'} it.`, 'secrets']);
  const recent = audit.rows.filter((x) => problemOf(x) && state.now - x.time < 86400);
  if (recent.length) {
    const s = sentence(recent[0]);
    out.push([s.tone, `${s.title} ${ago(recent[0].time)}` + (recent.length > 1 ? ` (and ${plural(recent.length - 1, 'other problem')} today)` : ''), 'activity']);
  }
  return out;
}
function renderHealth() {
  const items = attention();
  const bad = items.filter((i) => i[0] === 'bad').length;
  const h = $('#health');
  h.hidden = false;
  h.replaceChildren(dot(bad ? 'bad' : items.length ? 'warn' : 'ok'), bad ? plural(bad, 'problem') : items.length ? plural(items.length, 'thing') + ' to check' : 'Healthy');
  h.onclick = () => go(items.length ? (items.some((i) => i[2] === 'broker') ? 'broker' : 'activity') : 'broker');
  $('#who').textContent = (state.owner && state.owner.login) || 'Owner';
  $('#sign-out').hidden = !token;
  const open = pendingAsks().length + audit.rows.filter((x) => problemOf(x) && state.now - x.time < 86400).length;
  $('#nav-count').hidden = !open;
  $('#nav-count').textContent = open;
}

function sentence(x) {
  const g = state.grants.find((g) => g.id === x.grant);
  const secret = g ? g.secret : 'grant ' + x.grant;
  const m = (x.machine || 'an unknown address') + (x.run ? ` (run ${x.run})` : '');
  const req = x.detail;
  const [kind, reason] = x.event.split(':');
  switch (kind) {
    case 'swapped': return { tone: 'ok', label: 'Swapped', title: `${m} used ${secret}`, detail: `${req} → ${x.status}` };
    case 'released': return { tone: 'warn', label: 'Real value', title: `${m} received the real ${secret}`, detail: 'Handed to vp run (real value grant)' };
    case 'issued': return { tone: '', label: 'Granted', title: `${secret} granted to ${m}`, detail: g ? grantWords(g) + (g.expires ? ', ' + (g.expires > state.now ? 'expires in ' + dur(g.expires - state.now) : 'expired') : '') : x.detail };
    case 'revoked': return { tone: '', label: 'Revoked', title: `${secret} revoked on ${m}`, detail: '' };
    case 'expired': return { tone: '', label: 'Expired', title: `${secret} expired on ${m}`, detail: '' };
    case 'restarted': return { tone: '', label: 'Restarted', title: 'Broker restarted', detail: x.detail };
    case 'widened': return { tone: 'warn', label: 'Widened', title: `${secret} on ${m} allowed one more request by an ask`, detail: x.detail };
    case 'not-swapped': return { tone: 'warn', label: 'Outside rules', title: `${m} sent ${secret} outside its rules`, detail: `${req}. The grant doesn't allow this request, so the placeholder went out unswapped and the API saw no real key.` };
    case 'rejected': {
      const owner = g ? g.machine : '';
      const why = {
        revoked: [`${m} used ${secret} after it was revoked`, 'Blocked by the broker. Something there still holds the old placeholder.'],
        expired: [`${m} used ${secret} after it expired`, 'Blocked by the broker. Grant it again if it is still needed.'],
        wrong_machine: [`${m} used ${secret}'s placeholder, which belongs to ${owner || 'another machine'}`, 'Blocked: a placeholder works only from its own machine. It may have been copied.'],
        secret_unavailable: [`${m} couldn't use ${secret}: the broker couldn't read it`, 'Its secret store did not return the value. Check the Broker tab.'],
        store_unavailable: [`${m} couldn't use ${secret}: the broker couldn't read it`, 'Its secret store did not return the value, so the broker refused the request. Check the Broker tab.'],
        no_client_credential: [`${m} sent ${secret} without its machine credential`, 'Blocked by the broker: the request came from the right address but without the proxy credential vp run adds. Start the program with vp run.'],
        run_expired: [`${m}'s run session expired`, 'Blocked before reading the credential. Start a new vp run; its parent must stay running to renew the lease.'],
        run_ended: [`${m}'s run session ended`, 'Blocked before reading the credential. The run ended or its machine token changed. Start a new vp run.'],
        paused: [`${m} couldn't use ${secret}: every grant is paused`, 'The proxy refused the broker\'s config, so the broker refuses every placeholder until it is fixed. Run vp apply on the broker to see why.'],
        outside_rules: [`${m} sent ${secret} outside its rules`, 'Blocked by the broker: the grant doesn\'t allow this request, so the API saw no key.'],
        trace_refused: [`${m} sent ${secret} on a TRACE request`, 'Blocked by the broker: TRACE asks the API to echo the request back, real key included, so it is never sent with a placeholder.'],
        rate_limited: [`${m} reached ${secret}'s request rate limit`, 'Wait 60 seconds before retrying. The grant counts admissions in a rolling window.'],
        max_requests: [`${m} used ${secret}'s total request allowance`, 'Ask the owner for a new grant if more requests are needed.'],
        budget_unavailable: [`${m} could not use ${secret}'s request budget`, 'The proxy refused the request before reading the credential. Ask the owner to run vp apply.'],
      }[reason] || [`${m}'s request with ${secret} was blocked`, `Reason: ${reason || 'unknown'}.`];
      return { tone: 'bad', label: reason === 'outside_rules' ? 'Outside rules' : 'Refused', title: why[0], detail: `${req ? req + '. ' : ''}${why[1]}` };
    }
    default: return { tone: '', label: kind, title: `${x.event}: ${secret} on ${m}`, detail: req };
  }
}
function eventRow(x) {
  const s = sentence(x);
  return el('div', { class: 'row' }, el('span', { class: 'ev-time muted small', title: when(x.time) }, ago(x.time)),
    el('span', {}, el('span', { class: 'badge' + (s.tone ? ' ' + s.tone : '') }, s.label)),
    el('div', { class: 'ev-body' }, el('span', { class: 'ev-title' }, s.title), s.detail ? el('span', { class: 'detail' }, s.detail) : null));
}

function go(tab, machine = '') {
  location.hash = machine ? '#/machine/' + encodeURIComponent(machine) : '#/' + tab;
}
function route() {
  const [, tab, arg] = location.hash.split('/');
  view.tab = ['machines', 'machine', 'secrets', 'activity', 'usage', 'broker', 'ask'].includes(tab) ? tab : 'machines';
  view.machine = tab === 'machine' ? decodeURIComponent(arg || '') : '';
  view.ask = tab === 'ask' ? decodeURIComponent(arg || '') : '';
  view.answered = null;
  view.menu = '';
  view.confirm = view.confirmNext || '';
  view.confirmNext = '';
  view.selected.clear();
  view.revoking = null;
  view.secretRevoke = '';
  view.ended = false;
  if (view.tab === 'machines' && view.adding) loadTailnet();
  render();
  window.scrollTo(0, 0);
  document.querySelector('[data-key="confirm-remove"]')?.focus();
}
function render() {
  if (!state) return;
  for (const a of document.querySelectorAll('nav a')) {
    const on = a.dataset.tab === view.tab || ((view.tab === 'machine' || view.tab === 'ask') && a.dataset.tab === 'machines');
    if (on) a.setAttribute('aria-current', 'page'); else a.removeAttribute('aria-current');
  }
  renderHealth();
  const focus = document.activeElement && document.activeElement.dataset.key;
  const expanded = new Set([...document.querySelectorAll('[data-usage-key][open]')].map((e) => e.dataset.usageKey));
  const views = { machines: machinesView, machine: machineView, secrets: secretsView, activity: activityView, usage: usageView, broker: brokerView, ask: askView };
  $('#app').replaceChildren(...views[view.tab]().flat().filter(Boolean));
  for (const e of document.querySelectorAll('[data-usage-key]')) if (expanded.has(e.dataset.usageKey)) e.open = true;
  if (focus) document.querySelector(`[data-key="${CSS.escape(focus)}"]`)?.focus();
}

const active = () => state.grants.filter((g) => g.state === 'active');
function grantChip(g) {
  return el('span', { class: 'chip ' + (g.mode === 'passthrough' ? 'real' : 'secret'), title: `${g.var} · ${grantWords(g)}` }, g.secret, g.mode === 'passthrough' ? dot('warn') : null);
}

function attentionBox() {
  const items = attention();
  if (!items.length) return null;
  return el('div', { class: 'alerts' }, items.map(([tone, text, to]) =>
    el('div', { class: 'alert ' + tone }, dot(tone), el('span', {}, text),
      el('button', { type: 'button', 'data-key': 'attn-' + to + text.length, onclick: () => { if (to === 'setup') { location.href = '/setup'; return; } if (to === 'activity') view.filter = 'problems'; if (to.startsWith('ask/')) location.hash = '#/' + to; else go(to); } }, to === 'setup' ? 'Continue setup' : to === 'broker' ? 'Fix' : to.startsWith('ask/') ? 'Review' : 'See why'))));
}

function machineMenu(m, n) {
  const open = view.menu === m.name;
  return el('div', { class: 'menu-wrap', role: 'cell' },
    el('button', { type: 'button', class: 'icon', 'aria-label': `Actions for ${m.name}`, 'aria-expanded': String(open), 'data-key': 'menu-' + m.name,
      onclick: (e) => { e.stopPropagation(); view.menu = open ? '' : m.name; render(); } }, '⋯'),
    open ? el('div', { class: 'menu', role: 'menu' },
      el('button', { type: 'button', role: 'menuitem', onclick: () => openSheet({ machine: m.name }) }, 'Grant a secret…'),
      el('button', { type: 'button', role: 'menuitem', onclick: () => go('machine', m.name) }, 'Details and activity'),
      el('button', { type: 'button', role: 'menuitem', onclick: () => newCode(m.name) }, 'New install command…'),
      el('hr'),
      el('button', { type: 'button', role: 'menuitem', class: 'bad', disabled: !n, onclick: () => { view.confirmNext = m.name; go('machine', m.name); } },
        n ? `Revoke ${allGrants(n)}…` : 'Nothing to revoke'),
      el('button', { type: 'button', role: 'menuitem', class: 'bad', onclick: () => { view.confirmNext = 'remove:' + m.name; go('machine', m.name); } }, 'Remove machine…')) : null);
}

function sortHeader(col, label) {
  if (!label) return el('span', { role: 'columnheader' });
  const sort = view.machineSort?.key === col.key ? view.machineSort.dir : '';
  return el('span', { role: 'columnheader', 'aria-sort': sort || 'none' },
    el('button', { type: 'button', class: 'sort' + (sort ? ' on' : ''), 'data-key': 'sort-' + col.key, onclick: () => {
      view.machineSort = nextSort(view.machineSort, col.key);
      sessionStorage.setItem(SORT_KEY, JSON.stringify(view.machineSort));
      render();
    } }, label, el('span', { class: 'sort-mark', 'aria-hidden': 'true' }, sort === 'ascending' ? '▲' : sort === 'descending' ? '▼' : '↕')));
}
const ledGroups = (name) => (state.groups || []).filter((g) => g.leader === name);
const enrolledBy = (name) => (state.groups || []).find((g) => g.led.includes(name));
function leaderNote(m) {
  const leads = ledGroups(m.name);
  if (leads.length) return leads.map((g) => `leads ${g.title}: ${g.led.length} of ${g.max}`).join(' · ');
  const by = enrolledBy(m.name);
  return by ? `enrolled by ${by.leader} for ${by.title}` : '';
}
function machinesView() {
  const holds = (m) => active().filter((g) => g.machine === m.name);
  const ms = sortMachines(state.machines, (m) => holds(m).length, view.machineSort);
  const rows = ms.map((m) => {
    const gs = holds(m);
    const s = seen(m);
    return el('div', { class: 'row', role: 'row' },
      el('span', { class: 'name', role: 'cell' }, dot(s ? s[0] : null), el('span', { class: 'lines' }, el('a', { href: '#/machine/' + encodeURIComponent(m.name) }, m.name),
        leaderNote(m) ? el('span', { class: 'muted small leader-note', 'data-leader': m.name }, leaderNote(m)) : null)),
      el('span', { class: 'c-ip mono muted', role: 'cell' }, m.ips.join(', ')),
      el('span', { class: 'c-holds chips', role: 'cell' }, gs.length ? gs.map(grantChip) : el('span', { class: 'muted' }, 'No secrets')),
      el('span', { class: 'c-seen muted small', role: 'cell' }, s ? s[1] : ''),
      machineMenu(m, gs.length));
  });
  const labels = [...MACHINE_COLUMNS.slice(0, 3).map((c) => c.label), ms.some((m) => m.seen !== undefined) ? 'Last request' : ''];
  return [
    pageHead(el('h1', {}, 'Machines'), `${plural(ms.length, 'machine')} · ${plural(active().length, 'active grant')}`,
      el('button', { type: 'button', 'data-key': 'add-machine', 'aria-expanded': String(view.adding), onclick: () => { view.adding = !view.adding; if (view.adding) loadTailnet(); render(); } }, '+ Add machine'),
      el('button', { type: 'button', class: 'primary', 'data-key': 'grant-top', onclick: () => openSheet({}) }, 'Grant a secret')),
    attentionBox(),
    view.adding ? addMachinePanel() : null,
    rows.length ? el('div', { class: 'list machines', role: 'table', 'aria-label': 'Machines' },
      el('div', { class: 'row head', role: 'row' }, MACHINE_COLUMNS.map((c, i) => sortHeader(c, labels[i])), el('span', { role: 'columnheader' }, el('span', { class: 'sr' }, 'Actions'))),
      rows)
      : el('div', { class: 'list machines' }, el('p', { class: 'empty' }, 'No machines yet. Add one from your tailnet with Add machine.')),
  ];
}

async function loadTailnet() {
  try {
    tailnet = await api('/api/tailnet');
  } catch (e) {
    tailnet = e.status === 404 ? { missing: true } : { peers: [], error: e.message };
  }
  render();
}
function addMachinePanel() {
  const parts = [];
  if (!tailnet) parts.push(el('p', { class: 'muted' }, 'Looking at your tailnet…'));
  else if (tailnet.missing) {
    parts.push(el('p', {}, 'On the broker, add the machines on your tailnet (tagged ', el('code', {}, 'tag:agent'), '):'),
      cmd('vp machine import'));
  } else {
    parts.push(el('p', {}, 'On your tailnet with ', el('code', {}, 'tag:agent'), ', not added yet'));
    if (tailnet.error) parts.push(el('p', { class: 'muted' }, tailnet.error));
    else if (!tailnet.peers.length) parts.push(el('p', { class: 'muted' }, 'None. Tag a machine tag:agent in Tailscale and it shows up here.'));
    for (const p of tailnet.peers || []) {
      parts.push(el('div', { class: 'bar' }, dot(), el('strong', {}, p.name), el('span', { class: 'mono muted' }, p.ips.join(', ')), el('span', { class: 'grow muted small' }, p.os || ''),
        el('button', { type: 'button', class: 'primary', 'data-key': 'add-' + p.name, onclick: (e) => addMachine(p.name, e.currentTarget) }, 'Add')));
    }
  }
  const issued = Object.entries(view.installs);
  if (!issued.length) parts.push(el('p', { class: 'muted small' }, 'Adding a machine gives you the command to run on it, with a one-time code. It installs the machine client: vp run, vp list and vp enroll; granting stays here.'));
  for (const [name, line] of issued) {
    parts.push(el('p', { class: 'small' }, 'On ', el('strong', {}, name), ', run this within an hour. Its code works once, from that machine only:'), cmd(line));
  }
  return el('div', { class: 'card panelbox' }, parts);
}
function cmd(text) {
  return el('div', { class: 'cmd' }, el('code', {}, text),
    el('button', { type: 'button', class: 'icon', 'aria-label': 'Copy', title: 'Copy', onclick: () => navigator.clipboard.writeText(text).then(() => toast('Copied'), () => toast('Copy failed; select the text instead', { bad: true })) }, '⧉'));
}
async function addMachine(name, button) {
  button.disabled = true;
  try {
    const r = await post('/api/machine', new URLSearchParams({ name }));
    view.installs[name] = r.install;
    toast(`Added ${name}. Run its install command there; it turns green on its first request.`);
    await load();
    await loadTailnet();
  } catch (e) {
    report(e);
    button.disabled = false;
  }
}

async function removeMachine(name, button) {
  button.disabled = true;
  try {
    await post('/api/machine/remove', new URLSearchParams({ name }));
    delete view.installs[name];
    toast(`Removed ${name}. Its token and placeholders now fail.`);
    go('machines');
    await load();
  } catch (e) {
    report(e);
    button.disabled = false;
  }
}

async function newCode(name) {
  view.menu = '';
  if (!confirm(`New install command for ${name}? Its current token stops working at once, until it runs the new command.`)) return render();
  try {
    const r = await post('/api/machine/code', new URLSearchParams({ name }));
    view.installs[name] = r.install;
    view.adding = true;
    toast(`New install command for ${name}; run it there within an hour.`);
    await load();
    await loadTailnet();
  } catch (e) {
    report(e);
  }
}

function machineView() {
  const m = state.machines.find((x) => x.name === view.machine);
  const back = el('a', { class: 'back', href: '#/machines' }, '← Machines');
  if (!m) return [back, el('p', { class: 'muted' }, `No machine named ${view.machine}.`)];
  const gs = state.grants.filter((g) => g.machine === m.name);
  const live = gs.filter((g) => g.state === 'active');
  const ended = gs.filter((g) => g.state !== 'active');
  const s = seen(m);
  const pickable = live.length > 1;
  const picked = live.filter((g) => view.selected.has(g.id));
  const going = view.revoking ? live.filter((g) => view.revoking.includes(g.id)) : [];
  const ask = (ids) => {
    view.confirm = '';
    view.revoking = ids;
    render();
    document.querySelector('[data-key="confirm-revoke"]')?.focus();
  };
  const pick = (ids, on) => {
    for (const id of ids) if (on) view.selected.add(id); else view.selected.delete(id);
    view.revoking = null;
    render();
  };
  const as = (g) => el('span', {}, grantChip(g), el('span', { class: 'muted' }, ' as '), el('span', { class: 'mono' }, g.var));
  const item = (g) => {
    const limited = g.state === 'active' && (g.rate || g.max_requests);
    const b = state.budgets?.[g.id];
    const known = limited && b?.available && b.rate === g.rate && b.max_requests === g.max_requests;
    const use = known ? [g.max_requests ? `${b.requests} of ${g.max_requests} requests used` : '', g.rate ? `${b.window_requests} of ${g.rate} this minute` : ''].filter(Boolean).join(' · ') : '';
    const warning = known && g.max_requests && b.requests >= g.max_requests ? 'At its request limit. Resets when the proxy restarts.'
      : known && g.rate && b.window_requests >= g.rate ? `Next request allowed at ${when(b.retry_at).slice(11)}.` : '';
    const lines = el('div', { class: 'lines' }, as(g),
      el('span', { class: 'muted small' }, [grantWords(g), grantStatus(g), usedWords(g), use].filter(Boolean).join(' · ')));
    const left = !pickable ? lines
      : g.state === 'active'
        ? el('label', { class: 'pick' }, el('input', { type: 'checkbox', 'data-key': 'pick-' + g.id, 'aria-label': `Select ${g.secret} as ${g.var}`, checked: view.selected.has(g.id),
          onchange: (e) => pick([g.id], e.target.checked) }), lines)
        : el('div', { class: 'pick' }, el('span', { class: 'pick-pad' }), lines);
    return el('div', { class: 'row item' + (g.state === 'active' ? '' : ' ended') }, el('div', { class: 'lines' }, left,
      limited && !known ? el('p', { class: 'muted small' }, "Request use unknown: the proxy didn't report it.") : null,
      warning ? el('p', { class: 'callout warn small', 'data-budget': g.id }, warning) : null),
      g.state === 'active'
        ? el('button', { type: 'button', 'data-key': 'revoke-' + g.id, 'aria-label': `Revoke ${g.secret} on ${m.name}…`, onclick: () => ask([g.id]) }, 'Revoke…')
        : null);
  };
  const all = el('input', { type: 'checkbox', 'data-key': 'pick-all', 'aria-label': 'Select all active grants', checked: picked.length === live.length,
    onchange: (e) => pick(live.map((g) => g.id), e.target.checked) });
  all.indeterminate = picked.length > 0 && picked.length < live.length;
  const pickHead = pickable ? el('div', { class: 'row item head' },
    el('label', { class: 'pick' }, all, el('span', {}, picked.length ? `${picked.length} of ${live.length} selected` : 'Select grants to revoke several at once')),
    picked.length ? el('div', { class: 'bar' },
      el('button', { type: 'button', class: 'link', 'data-key': 'pick-clear', onclick: () => pick(live.map((g) => g.id), false) }, 'Clear'),
      el('button', { type: 'button', class: 'outline-danger', 'data-key': 'revoke-picked', onclick: () => ask(picked.map((g) => g.id)) },
        picked.length === 1 ? 'Revoke…' : `Revoke ${picked.length}…`)) : null) : null;
  const confirmGrants = () => {
    const one = going.length === 1;
    const real = going.filter((g) => g.mode === 'passthrough');
    return el('div', { class: 'dialog', role: 'alertdialog', 'aria-label': 'Confirm revoke' },
      el('p', {}, one
        ? [`Revoke ${going[0].secret} on ${m.name}? Programs there lose `, el('span', { class: 'mono' }, going[0].var), ' now, and the grant can\'t be brought back.']
        : `Revoke ${going.length} grants on ${m.name}? Programs there lose these now, and these grants can't be brought back:`),
      one ? null : el('ul', { class: 'losing' }, going.map((g) => el('li', {}, as(g)))),
      realWarning(real),
      el('div', { class: 'bar gap-top' },
        el('button', { type: 'button', class: 'danger', 'data-key': 'confirm-revoke', onclick: (e) => revoke('grant', going.map((g) => g.id), e.currentTarget) }, one ? 'Revoke it' : `Revoke ${going.length}`),
        el('button', { type: 'button', 'data-key': 'cancel-revoke', onclick: () => { view.revoking = null; render(); } }, 'Cancel')));
  };
  const recent = audit.rows.filter((x) => x.machine === m.name).slice(0, 6);
  const by = enrolledBy(m.name);
  const confirmRemove = () => {
    const held = (state.groups || []).filter((g) => g.holders.includes(m.name));
    const asks = pendingAsks().filter((a) => a.machine === m.name).length;
    return el('div', { class: 'dialog', role: 'alertdialog', 'aria-label': 'Confirm remove' },
      el('p', {}, el('strong', {}, `Remove ${m.name}`)),
      el('ul', { class: 'losing' },
        el('li', {}, 'Revokes its token'),
        live.length ? el('li', {}, `Revokes ${plural(live.length, 'grant')}`) : null,
        held.map((g) => el('li', {}, `Removes it from group ${g.title}`)),
        ledGroups(m.name).map((g) => el('li', {}, `Ends its role as leader of group ${g.title}`)),
        by ? el('li', {}, `Gives ${by.leader} its slot in group ${by.title} back`) : null,
        asks ? el('li', {}, `Drops ${plural(asks, 'pending ask')}`) : null),
      el('div', { class: 'bar gap-top' },
        el('button', { type: 'button', class: 'danger', 'data-key': 'confirm-remove', onclick: (e) => removeMachine(m.name, e.currentTarget) }, `Remove ${m.name}`),
        el('button', { type: 'button', 'data-key': 'cancel-remove', onclick: () => { view.confirm = ''; render(); } }, 'Cancel')));
  };
  const leads = ledGroups(m.name).map((g) => [
    el('div', { class: 'section-head' }, el('h2', {}, `Leads group ${g.title}`),
      el('span', { class: 'muted small' }, `${g.led.length} of ${g.max} machines at once`)),
    el('div', { class: 'list', 'data-leads': g.name },
      el('p', { class: 'muted small row' }, `With its own token, ${m.name} enrolls machines that hold ${g.title} (vp group enroll ${g.name}) and removes the ones it enrolled. It can't change the group. On the broker, vp group leader ${g.name} off stops it; the machines below keep working until you remove them.`),
      g.led.length ? g.led.map((n) => { const x = state.machines.find((y) => y.name === n); const ss = x ? seen(x) : null;
        return el('div', { class: 'row item' }, el('div', { class: 'lines' }, el('span', { class: 'name' }, dot(ss ? ss[0] : null), el('a', { href: '#/machine/' + encodeURIComponent(n) }, n)), el('span', { class: 'muted small' }, ss ? ss[1] : 'no request yet')),
          el('button', { type: 'button', class: 'outline-danger', 'data-key': 'remove-' + n, 'aria-label': `Remove ${n}…`, onclick: () => { view.confirmNext = 'remove:' + n; go('machine', n); } }, 'Remove…')); })
        : el('p', { class: 'empty' }, 'No machines enrolled right now.'))]).flat();
  return [
    back,
    pageHead(el('div', { class: 'title-line' }, dot(s ? s[0] : null), el('h1', {}, m.name)),
      [el('span', { class: 'mono' }, m.ips.join(', ')), s ? ' · ' + s[1] : '',
        by ? [' · enrolled by ', el('a', { href: '#/machine/' + encodeURIComponent(by.leader) }, by.leader), ` for group ${by.title}`] : '']),
    ...leads,
    el('div', { class: 'section-head' }, el('h2', {}, 'Secrets on this machine'),
      el('button', { type: 'button', class: 'primary', 'data-key': 'grant-m', onclick: () => openSheet({ machine: m.name }) }, 'Grant a secret')),
    el('div', { class: 'list' }, pickHead,
      live.length ? live.map(item) : el('p', { class: 'empty' }, 'Holds no secrets. Programs here get nothing from vp run.'),
      ended.length ? el('div', { class: 'row' }, el('button', { type: 'button', class: 'link', 'data-key': 'ended', onclick: () => { view.ended = !view.ended; render(); } },
        (view.ended ? 'Hide ' : 'Show ') + plural(ended.length, 'ended grant'))) : null,
      view.ended ? ended.map(item) : null),
    el('div', { class: 'section-head' }, el('h2', {}, 'Recent activity'),
      el('button', { type: 'button', class: 'link', onclick: () => { view.filter = 'all'; view.fmachine = m.name; view.fgrant = ''; go('activity'); } }, 'All activity')),
    el('div', { class: 'list events' }, recent.length ? recent.map(eventRow) : el('p', { class: 'empty' }, 'Nothing yet.')),
    el('div', { class: 'list danger-zone gap-top' },
      el('div', { class: 'row' }, el('span', { class: 'muted' }, 'Lost this machine, or think it is compromised?'),
        el('button', { type: 'button', class: 'outline-danger', 'data-key': 'revoke-all', disabled: !live.length, onclick: () => { view.revoking = null; view.confirm = m.name; render(); document.querySelector('[data-key="confirm-all"]')?.focus(); } },
          live.length ? `Revoke ${allGrants(live.length)}…` : 'Nothing to revoke')),
      el('div', { class: 'row' }, el('span', { class: 'muted' }, 'Done with this machine?'),
        el('button', { type: 'button', class: 'outline-danger', 'data-key': 'remove-machine', onclick: () => { view.revoking = null; view.confirm = 'remove:' + m.name; render(); document.querySelector('[data-key="confirm-remove"]')?.focus(); } }, 'Remove machine…'))),
    going.length ? confirmGrants() : view.confirm === m.name
      ? el('div', { class: 'dialog', role: 'alertdialog', 'aria-label': 'Confirm revoke all' }, el('p', {}, `Revoke ${allGrants(live.length)} on ${m.name}? Programs there lose every secret now, and these grants can't be brought back.`),
        el('div', { class: 'bar gap-top' },
          el('button', { type: 'button', class: 'danger', 'data-key': 'confirm-all', onclick: (e) => revoke('machine', m.name, e.currentTarget) }, live.length === 1 ? 'Revoke it' : 'Revoke all'),
          el('button', { type: 'button', 'data-key': 'cancel-all', onclick: () => { view.confirm = ''; render(); } }, 'Cancel')))
      : null,
    view.confirm === 'remove:' + m.name ? confirmRemove() : null,
  ];
}

const connections = () => (state.health && state.health.oauth) || [];
const connectionOf = (e) => connections().find((o) => e.fields.includes(o.name));
function entries() {
  const by = new Map();
  const named = new Set(connections().map((o) => o.name));
  for (const s of state.secrets) {
    if (!by.has(s.entry)) by.set(s.entry, { key: s.entry, title: named.has(s.name) ? s.name : s.title, fields: [], missing: [] });
    const e = by.get(s.entry);
    e.fields.push(s.name);
    if (s.missing) e.missing.push(s);
  }
  return [...by.values()].sort((a, b) => a.title.localeCompare(b.title));
}
const entryOf = (name) => entries().find((e) => e.fields.includes(name));
const grantable = (e) => e.fields.filter((n) => !e.missing.some((m) => m.name === n));
function secretsView() {
  const live = active();
  const real = live.filter((g) => g.mode === 'passthrough').length;
  const rows = entries().map((e) => {
    const gs = live.filter((g) => e.fields.includes(g.secret));
    const machines = [...new Set(gs.map((g) => g.machine))];
    const open = view.secretRevoke === e.key && gs.length > 0;
    const gone = e.missing[0];
    const o = connectionOf(e);
    return [el('div', { class: 'row item' },
      el('div', { class: 'lines' }, el('strong', {}, e.title),
        o ? el('span', { class: 'muted small' }, dot(o.error ? 'bad' : 'ok'), ' ', o.dead && o.reconnect ? `Signed out: the provider no longer accepts its refresh token (${o.code}). Reconnect signs in again with the same app; machines keep their grants.`
          : o.error || `Signed in${o.login ? ' as ' + o.login : ''}. The broker renews its token by itself.`) : null,
        gone ? el('span', { class: 'small' }, dot('bad'), ` ${e.missing.length === e.fields.length ? 'Gone' : plural(e.missing.length, 'field') + ' gone'} from ${gone.from || 'its store'} since ${when(gone.missing)}. Its grants fail until it is back there; revoke them and vp removes it.`) : null,
        machines.length ? el('span', { class: 'chips' }, machines.map((m) => el('a', { class: 'chip', href: '#/machine/' + encodeURIComponent(m), title: gs.filter((g) => g.machine === m).map(grantWords).join('\n') }, m, gs.some((g) => g.machine === m && g.mode === 'passthrough') ? dot('warn') : null)))
          : el('span', { class: 'muted small' }, 'No machine holds it')),
      el('div', { class: 'bar' },
        o && o.reconnect ? el('button', { type: 'button', class: o.error ? 'primary' : '', 'data-key': 'reconnect-' + o.name, onclick: (ev) => reconnect(o.name, ev.currentTarget) }, 'Reconnect') : null,
        gs.length ? el('button', { type: 'button', class: 'outline-danger', 'data-key': 'revoke-e-' + e.key, 'aria-expanded': String(open), onclick: () => {
          view.secretRevoke = open ? '' : e.key;
          view.selected = new Set(open ? [] : gs.map((g) => g.id));
          render();
          document.querySelector('[data-key="confirm-revoke"]')?.focus();
        } }, 'Revoke…') : null,
        grantable(e).length ? el('button', { type: 'button', 'data-key': 'grant-e-' + e.key, onclick: () => openSheet({ secret: 'i:' + e.key }) }, 'Grant…') : null)),
    open ? secretRevokeBox({ name: e.title }, gs) : null];
  });
  const connecting = view.connect;
  return [
    pageHead(el('h1', {}, 'Secrets'), [live.length ? `${live.length - real} of ${plural(live.length, 'active grant')} hand out placeholders.` : 'No active grants.',
      real ? ` ${real} ${real === 1 ? 'hands' : 'hand'} out a real value.` : null],
      el('button', { type: 'button', 'data-key': 'connect-chatgpt', disabled: !!(connecting && connecting.code && !connecting.error), onclick: (ev) => startChatgpt(freeName('chatgpt'), ev.currentTarget) }, 'Sign in with ChatGPT'),
      el('button', { type: 'button', 'data-key': 'connect-new', 'aria-expanded': String(!!connecting && !connecting.code), onclick: () => { view.connect = connecting && !connecting.code ? null : {}; connectForm = null; render(); document.querySelector('[data-key="connect-name"]')?.focus(); } }, '+ Connect an account')),
    connecting ? (connecting.code ? connectDevice(connecting) : connecting.url ? connectWait(connecting) : (connectForm ||= connectPanel())) : null,
    el('div', { class: 'list' }, rows.length ? rows.flat() : el('p', { class: 'empty' }, `Nothing yet. Connect ${storesWord()} on the setup page, and its entries appear here within a minute.`)),
    ...groupsSection(),
  ];
}
const followLabel = 'Give new secrets to this group\'s machines right away';
function groupParams(action, group, secrets = []) {
  const q = new URLSearchParams({ action, group });
  for (const s of secrets) q.append('secret', s);
  return q;
}
async function groupPost(action, group, secrets, button) {
  if (button) button.disabled = true;
  try {
    const r = await post('/api/group', groupParams(action, group, secrets));
    toast(r.message);
    return true;
  } catch (e) {
    if (button) button.disabled = false;
    if (e.message !== 'unauthorized') toast(e.message, { bad: true });
    return false;
  } finally {
    await load().catch(report);
  }
}
function groupPanel(g) {
  const members = new Set(g ? g.members : []);
  const err = el('p', { class: 'error', role: 'alert' });
  const name = g ? null : el('input', { name: 'group', required: true, maxlength: 60, placeholder: 'Personal assistants', 'data-key': 'group-name' });
  const close = () => { view.groupEdit = ''; groupForm = null; render(); };
  return el('form', { class: 'card panelbox', autocomplete: 'off', 'data-key': 'group-form', onsubmit: async (ev) => {
    ev.preventDefault();
    err.textContent = '';
    const keys = [...ev.currentTarget.querySelectorAll('input[name=entry]:checked')].map((i) => i.value);
    const picked = entries().filter((e) => keys.includes(e.key)).flatMap((e) => e.fields);
    const group = g ? g.name : name.value.trim();
    const add = picked.filter((n) => !members.has(n));
    const rm = [...members].filter((n) => !picked.includes(n));
    if (!picked.length && !g) return (err.textContent = 'Pick at least one entry for the group.');
    if (!picked.length) return (err.textContent = `To empty ${g.title}, delete the group instead.`);
    const button = ev.submitter || ev.currentTarget.querySelector('button[type=submit]');
    button.disabled = true;
    try {
      const said = [];
      if (add.length) said.push((await post('/api/group', groupParams('add', group, add))).message);
      if (rm.length) said.push((await post('/api/group', groupParams('rm', group, rm))).message);
      view.groupEdit = '';
      groupForm = null;
      toast(said.join('\n') || 'Nothing changed.');
      await load();
    } catch (e) {
      button.disabled = false;
      if (e.message !== 'unauthorized') err.textContent = e.message;
    }
  } },
  name ? el('label', { class: 'field' }, 'Group name', name) : null,
  el('p', { class: 'muted small' }, g ? `Tick the secrets in ${g.title}. A secret you add reaches the machines that have the group only once you approve each one${g.follow ? ', unless the group gives new secrets right away' : ''}. A secret you untick loses the grants it gave through the group; direct grants stay.`
    : 'Tick the secrets that belong together, such as the keys a project uses. Then grant the group to a machine in one step: each secret goes only to its own provider or the website saved in its item.'),
  el('div', { class: 'picks group-picks' }, state.secrets.length ? entries().map((e) => el('label', { class: 'pick' },
    el('input', { type: 'checkbox', name: 'entry', value: e.key, checked: e.fields.some((n) => members.has(n)), 'data-key': 'group-pick-' + e.key }),
    el('span', {}, e.title))) : el('p', { class: 'empty' }, 'No entries yet.')),
  err,
  el('div', { class: 'bar' }, el('span', { class: 'grow' }),
    el('button', { type: 'button', 'data-key': 'group-cancel', onclick: close }, 'Cancel'),
    el('button', { type: 'submit', class: 'primary', 'data-key': 'group-save' }, g ? 'Save' : 'Create group')));
}
function groupsSection() {
  const gs = state.groups || [];
  const editing = view.groupEdit || '';
  const rows = gs.map((g) => {
    const open = editing === g.name;
    const deleting = view.confirm === 'group:' + g.name;
    return [el('div', { class: 'row item' },
      el('div', { class: 'lines' }, el('span', {}, el('strong', {}, g.title), g.title !== g.name ? el('span', { class: 'mono muted small' }, ' @' + g.name) : null),
        el('span', { class: 'chips' }, g.members.length ? [...new Set(g.members.map((m) => (entryOf(m) || { title: m }).title))].map((t) => el('span', { class: 'chip secret' }, t)) : el('span', { class: 'muted small' }, 'No entries')),
        el('span', { class: 'muted small' }, g.holders.length ? `Held by ${g.holders.join(', ')}` : 'No machine holds it'),
        el('label', { class: 'pick small' }, el('input', { type: 'checkbox', 'data-key': 'group-follow-' + g.name, checked: g.follow,
          onchange: (e) => groupPost(e.target.checked ? 'follow' : 'unfollow', g.name, [], e.target) }),
          el('span', {}, followLabel)),
        el('span', { class: 'muted small' }, 'When you add a secret to this group later, machines that have the group get it at once. Unticked, you approve each one first.')),
      el('div', { class: 'bar' },
        el('button', { type: 'button', class: 'outline-danger', 'data-key': 'group-delete-' + g.name, onclick: () => { view.confirm = deleting ? '' : 'group:' + g.name; render(); document.querySelector('[data-key="confirm-group-delete"]')?.focus(); } }, 'Delete…'),
        el('button', { type: 'button', 'data-key': 'group-edit-' + g.name, 'aria-expanded': String(open), onclick: () => { view.groupEdit = open ? '' : g.name; groupForm = null; render(); } }, 'Edit'),
        el('button', { type: 'button', 'data-key': 'group-grant-' + g.name, disabled: !g.members.length, onclick: () => openSheet({ secret: 'g:' + g.name }) }, 'Grant…'))),
    open ? el('div', { class: 'row' }, (groupForm ||= groupPanel(g))) : null,
    deleting ? el('div', { class: 'dialog', role: 'alertdialog', 'aria-label': `Delete group ${g.title}` },
      el('p', {}, `Delete group ${g.title}? ${g.holders.length ? `${g.holders.join(', ')} ${g.holders.length === 1 ? 'loses' : 'lose'} the grants ${g.holders.length === 1 ? 'it' : 'they'} got through the group now. ` : ''}Grants made directly stay, and the secrets stay on the broker.`),
      el('div', { class: 'bar gap-top' },
        el('button', { type: 'button', class: 'danger', 'data-key': 'confirm-group-delete', onclick: (e) => { view.confirm = ''; groupPost('delete', g.name, [], e.currentTarget); } }, 'Delete group'),
        el('button', { type: 'button', 'data-key': 'cancel-group-delete', onclick: () => { view.confirm = ''; render(); } }, 'Cancel'))) : null];
  });
  return [
    el('div', { class: 'section-head' }, el('h2', {}, 'Groups'),
      el('button', { type: 'button', 'data-key': 'group-new', 'aria-expanded': String(editing === '+new'), onclick: () => { view.groupEdit = editing === '+new' ? '' : '+new'; groupForm = null; render(); } }, '+ New group')),
    editing === '+new' ? (groupForm ||= groupPanel(null)) : null,
    el('div', { class: 'list' }, rows.length ? rows.flat() : el('p', { class: 'empty' }, 'No groups yet. A group names secrets that go together, so a machine gets them all in one grant.')),
  ];
}
function secretRevokeBox(s, gs) {
  const picked = gs.filter((g) => view.selected.has(g.id));
  const real = picked.filter((g) => g.mode === 'passthrough');
  const close = () => { view.secretRevoke = ''; view.selected.clear(); render(); };
  return el('div', { class: 'dialog', role: 'alertdialog', 'aria-label': `Revoke ${s.name}` },
    el('p', {}, `Revoke ${s.name} on these machines? Programs there lose it now, and these grants can't be brought back. Untick any that should keep it.`),
    el('ul', { class: 'losing picks' }, gs.map((g) => el('li', {}, el('label', { class: 'pick' },
      el('input', { type: 'checkbox', 'data-key': 'pick-' + g.id, checked: view.selected.has(g.id),
        onchange: (e) => { if (e.target.checked) view.selected.add(g.id); else view.selected.delete(g.id); render(); } }),
      el('span', { class: view.selected.has(g.id) ? '' : 'muted' }, el('strong', {}, g.machine), view.selected.has(g.id) ? ' loses ' : ' keeps ',
        el('span', { class: 'mono' }, g.var), g.mode === 'passthrough' ? ' (real value)' : ''))))),
    realWarning(real),
    el('div', { class: 'bar gap-top' },
      el('button', { type: 'button', class: 'danger', 'data-key': 'confirm-revoke', disabled: !picked.length, onclick: (e) => revoke('grant', picked.map((g) => g.id), e.currentTarget) },
        !picked.length ? 'Nothing picked' : picked.length === 1 ? `Revoke on ${picked[0].machine}` : `Revoke ${picked.length}`),
      el('button', { type: 'button', 'data-key': 'cancel-revoke', onclick: close }, 'Cancel')));
}
function realWarning(real) {
  if (!real.length) return null;
  const where = [...new Set(real.map((g) => g.machine))];
  const secrets = [...new Set(real.map((g) => g.secret))];
  return el('p', { class: 'gap-top' }, `${secrets.join(', ')} ${secrets.length === 1 ? 'hands' : 'hand'} out the real value. Revoking stops new copies but doesn't take back ${where.length === 1 ? `one ${where[0]} already has` : 'copies those machines already have'}; rotate it in ${stores().length > 1 ? 'its store' : storesWord()} if that matters.`);
}
function connectPanel() {
  const c = state.connect || { ui: '', loopback: '', presets: [] };
  const err = el('p', { class: 'error', role: 'alert' });
  const preset = el('select', { name: 'preset', 'data-key': 'connect-preset' },
    c.presets.map((p) => el('option', { value: p.name }, cap(p.name))), el('option', { value: '' }, 'Other OAuth server'));
  const name = el('input', { name: 'name', required: true, maxlength: 64, spellcheck: 'false', autocomplete: 'off', pattern: '[A-Za-z0-9_][A-Za-z0-9._\\-]*', title: 'Letters, digits, . _ and -', 'data-key': 'connect-name' });
  const issuer = el('input', { name: 'issuer', type: 'url', spellcheck: 'false', autocomplete: 'off', placeholder: 'https://mcp.example.com', 'data-key': 'connect-issuer' });
  const clientId = el('input', { name: 'client_id', spellcheck: 'false', autocomplete: 'off', 'data-key': 'connect-client-id' });
  const secret = el('input', { name: 'client_secret', type: 'password', autocomplete: 'new-password', placeholder: 'leave empty for a public app', 'data-key': 'connect-secret' });
  const scope = el('input', { name: 'scope', spellcheck: 'false', autocomplete: 'off', 'data-key': 'connect-scope' });
  const issuerField = el('label', { class: 'field' }, 'Issuer URL', issuer);
  const idHint = el('small', { class: 'muted' });
  const redirect = el('p', { class: 'small' });
  const submit = el('button', { type: 'submit', class: 'primary', 'data-key': 'connect-start' });
  const scopeHint = el('small', { class: 'muted' });
  let shown = null;
  const sync = () => {
    const p = c.presets.find((x) => x.name === preset.value);
    const base = c.ui || location.origin;
    const broker = (!p || p.broker) && (base.startsWith('https://') || /^http:\/\/(127\.0\.0\.1|localhost|\[::1\])(:|\/|$)/.test(base));
    issuerField.hidden = !!p;
    issuer.required = !p;
    name.placeholder = p ? p.name : 'mcp';
    if (preset.value !== shown) {
      shown = preset.value;
      scope.value = p ? p.scopes : '';
    }
    scope.placeholder = p ? '' : 'most servers need none';
    scopeHint.textContent = p ? `vp's defaults for ${cap(p.name)}; remove any your app doesn't have` : 'separated by spaces';
    clientId.required = !!p && !p.shared;
    idHint.textContent = !p ? 'optional when the server registers apps itself' : p.shared ? 'optional: vp has a shared app' : 'from the app you registered';
    const uri = broker ? `${base}/oauth/${name.value.trim() || name.placeholder}/callback` : p ? p.redirect : c.loopback;
    redirect.replaceChildren('The app must have this redirect URI registered, exactly: ', el('code', {}, uri),
      broker ? '. After you sign in, the browser comes straight back here.' : `. ${p ? cap(p.name) + ' takes only a loopback redirect, so' : 'Without an HTTPS address for this page,'} the browser ends on a page that doesn't load; you paste its address here.`);
    submit.textContent = `Sign in at ${p ? p.site : 'the server'}`;
  };
  for (const e of [preset, name]) for (const t of ['input', 'change']) e.addEventListener(t, sync);
  sync();
  const close = () => { view.connect = null; connectForm = null; render(); };
  return el('form', { class: 'card panelbox', autocomplete: 'off', 'data-key': 'connect-form', onsubmit: async (ev) => {
    ev.preventDefault();
    err.textContent = '';
    const q = new URLSearchParams(new FormData(ev.currentTarget));
    q.set('origin', location.origin);
    submit.disabled = true;
    try {
      signIn(await post('/api/oauth/start', q), name.value.trim());
    } catch (e) {
      submit.disabled = false;
      if (e.message !== 'unauthorized') err.textContent = e.message;
    }
  } },
  el('h2', {}, 'Connect an account'),
  el('p', { class: 'muted small' }, 'Sign in once with an OAuth app you registered at the provider. The broker keeps the tokens in your password manager and renews them; machines you grant it to get a placeholder.', tokensWhere()),
  el('div', { class: 'form-row' },
    el('label', { class: 'field' }, 'Provider', preset),
    el('label', { class: 'field grow' }, 'Name', name)),
  issuerField,
  el('div', { class: 'form-row' },
    el('label', { class: 'field grow' }, el('span', {}, 'Client ID ', idHint), clientId),
    el('label', { class: 'field grow' }, el('span', {}, 'Client secret ', el('small', { class: 'muted' }, 'optional')), secret)),
  el('label', { class: 'field' }, el('span', {}, 'Scopes ', scopeHint), scope),
  redirect,
  err,
  el('div', { class: 'bar' }, el('span', { class: 'grow' }),
    el('button', { type: 'button', 'data-key': 'connect-cancel', onclick: close }, 'Cancel'),
    submit));
}
function signIn(r, name) {
  if (r.code) {
    view.connect = { name, url: r.url, code: r.code };
    connectForm = null;
    render();
    document.querySelector('[data-key="connect-open"]')?.focus();
    return watchDevice(name);
  }
  if (!r.loopback) return location.assign(r.url);
  view.connect = { name, url: r.url, redirect: r.redirect };
  connectForm = null;
  render();
  document.querySelector('[data-key="connect-open"]')?.focus();
}
function tokensWhere() {
  const a = stores().find((s) => s.active);
  return a ? ` Tokens are saved in ${a.name} (${a.tokens || a.label}).` : '';
}
async function moveTokens(button) {
  button.disabled = true;
  try {
    const r = await post('/api/oauth/move', new URLSearchParams());
    toast(r.lines[r.lines.length - 1] || 'Moved');
    await load();
  } catch (e) {
    button.disabled = false;
    if (e.message !== 'unauthorized') toast(e.message, { bad: true });
  }
}
async function reconnect(name, button) {
  button.disabled = true;
  try {
    signIn(await post('/api/oauth/start', new URLSearchParams({ name, reconnect: '1', origin: location.origin })), name);
  } catch (e) {
    button.disabled = false;
    if (e.message !== 'unauthorized') toast(e.message, { bad: true });
  }
}
function connectWait(w) {
  const site = new URL(w.url).host;
  return el('div', { class: 'card panelbox', 'data-key': 'connect-wait' },
    el('h2', {}, `Sign in to connect ${w.name}`),
    el('ol', { class: 'howto' },
      el('li', {}, el('a', { class: 'button primary', href: w.url, target: '_blank', rel: 'noopener noreferrer', 'data-key': 'connect-open' }, `Open ${site} ↗`)),
      el('li', {}, 'Approve there. The browser then ends on ', el('code', {}, w.redirect), ', a page that doesn\'t load. Copy that page\'s whole address.'),
      el('li', {}, 'Paste it here. It works only with this sign-in, for 10 minutes.', oauthPaste('', w.redirect))),
    el('div', { class: 'bar' }, el('span', { class: 'grow' }),
      el('button', { type: 'button', 'data-key': 'connect-cancel', onclick: () => { view.connect = null; render(); } }, 'Cancel')));
}
async function watchDevice(name) {
  while (view.connect && view.connect.name === name && view.connect.code && !view.connect.error) {
    await new Promise((done) => setTimeout(done, 2000));
    if (!view.connect || view.connect.name !== name || !view.connect.code) return;
    let r;
    try {
      r = await post('/api/oauth/device', new URLSearchParams({ name }));
    } catch (e) {
      if (e.message === 'unauthorized') return;
      continue;
    }
    if (r.state === 'connected') {
      view.connect = null;
      await load();
      return openConnected(name);
    }
    if (r.state !== 'waiting') {
      view.connect.error = r.message;
      render();
    }
  }
}
const freeName = (base) => {
  const taken = new Set(state.secrets.map((s) => s.name));
  let n = base;
  for (let i = 2; taken.has(n); i++) n = `${base}-${i}`;
  return n;
};
async function startChatgpt(name, button) {
  button.disabled = true;
  try {
    signIn(await post('/api/oauth/start', new URLSearchParams({ name, preset: 'chatgpt', origin: location.origin })), name);
  } catch (e) {
    button.disabled = false;
    if (e.message !== 'unauthorized') toast(e.message, { bad: true });
  }
}
function connectDevice(w) {
  const cancel = () => {
    if (!w.error) post('/api/oauth/device', new URLSearchParams({ name: w.name, cancel: '1' })).catch(() => {});
    view.connect = null;
    render();
  };
  const again = (ev) => startChatgpt(w.name, ev.currentTarget);
  return el('div', { class: 'card panelbox', 'data-key': 'connect-device' },
    el('h2', {}, `Sign in to ChatGPT to connect ${w.name}`),
    el('p', { class: 'muted small' }, `The broker keeps the tokens in your password manager and renews them; machines you grant ${w.name} to get a placeholder and call Codex's model endpoint on chatgpt.com with your plan. ${(state.connect && state.connect.chatgpt) || ''}`),
    el('ol', { class: 'howto' },
      el('li', {}, el('a', { class: 'button primary', href: w.url, target: '_blank', rel: 'noopener noreferrer', 'data-key': 'connect-open' }, `Open ${new URL(w.url).host}${new URL(w.url).pathname} ↗`)),
      el('li', {}, el('div', {}, 'Enter this code there, and approve. It works for 15 minutes.'), el('div', { class: 'device-code mono', 'data-key': 'device-code' }, w.code)),
      el('li', {}, w.error ? el('span', { class: 'error', role: 'alert' }, w.error) : el('span', { class: 'muted' }, dot(null), ' Waiting for your approval. This page continues by itself.'))),
    el('div', { class: 'bar' }, el('span', { class: 'grow' }),
      el('button', { type: 'button', 'data-key': 'connect-cancel', onclick: cancel }, w.error ? 'Close' : 'Cancel'),
      w.error ? el('button', { type: 'button', class: 'primary', 'data-key': 'connect-again', onclick: again }, 'Get a new code') : null));
}
function openConnected(name) {
  openSheet({ secret: 's:' + name }, `Signed in: ${name} is connected, and the broker renews its token by itself. Give it to a machine now, or close this and grant it later.`);
}
function oauthPaste(note, redirect = 'http://127.0.0.1:8790/callback') {
  const url = el('input', { name: 'url', spellcheck: 'false', placeholder: redirect + '?code=…&state=…', 'data-key': 'oauth-url' });
  const err = el('p', { class: 'error', role: 'alert' });
  return el('form', { class: note ? 'card panelbox' : 'lines', autocomplete: 'off', onsubmit: async (ev) => {
    ev.preventDefault();
    err.textContent = '';
    try {
      const r = await api('/api/oauth/paste', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ url: url.value.trim() }) });
      url.value = '';
      if (r.connected) view.connect = null;
      else toast(r.message);
      await load();
      if (r.connected) openConnected(r.connected);
    } catch (e) {
      if (e.message !== 'unauthorized') err.textContent = e.message;
    }
  } },
  note ? el('p', { class: 'muted small' }, note) : null,
  el('div', { class: 'form-row' },
    el('label', { class: 'field grow' }, 'Address the sign-in ended on', url),
    el('button', { type: 'submit', class: 'primary' }, 'Finish sign-in')),
  err);
}
function storeSwitch() {
  const now = stores().find((s) => s.active) || stores()[0];
  const opVault = (stores().find((s) => s.scheme === 'op') || {}).label || '';
  const sw = view.storeSwitch || (view.storeSwitch = { scheme: now.scheme, vault: opVault, preview: null, error: '', busy: false });
  const to = stores().find((s) => s.scheme === sw.scheme) || now;
  const target = () => to.scheme + '|' + (to.scheme === 'op' ? sw.vault.trim() : '');
  const run = async () => {
    const dry = !sw.preview || sw.preview.target !== target();
    sw.error = '';
    sw.busy = true;
    render();
    try {
      const r = await post('/api/store/switch', new URLSearchParams({ store: to.scheme, vault: to.scheme === 'op' ? sw.vault.trim() : '', dry_run: dry ? '1' : '' }));
      if (dry) sw.preview = { target: target(), lines: r.lines.filter((l) => !l.startsWith('dry run')) };
      else {
        view.storeSwitch = null;
        toast(r.lines[r.lines.length - 1] || 'Switched');
        await load();
      }
    } catch (e) {
      sw.preview = null;
      if (e.message !== 'unauthorized') sw.error = e.message;
    }
    sw.busy = false;
    render();
  };
  const ready = sw.preview && sw.preview.target === target();
  const pick = el('select', { name: 'store', 'data-key': 'switch-store', disabled: sw.busy, onchange: (ev) => { sw.scheme = ev.target.value; sw.error = ''; render(); } },
    stores().map((s) => el('option', { value: s.scheme, selected: s.scheme === to.scheme }, s.name + (s.active ? ' (active)' : ''))));
  const vault = to.scheme === 'op' ? el('label', { class: 'field grow' }, 'Vault',
    el('input', { name: 'vault', spellcheck: 'false', required: true, value: sw.vault, 'data-key': 'switch-vault', disabled: sw.busy, oninput: (ev) => { sw.vault = ev.target.value; } })) : null;
  return el('form', { class: 'card panelbox', autocomplete: 'off', onsubmit: (ev) => { ev.preventDefault(); run(); } },
    el('p', { class: 'muted small' }, `Password manager: ${now.name}${now.label ? ' (' + now.label + ')' : ''}. Switching moves every secret and OAuth connection into the one you pick, matching each by its item and field names; grants, placeholders and machines stay as they are. `,
      el('a', { href: '/setup' }, 'Connect another password manager'), '.'),
    el('div', { class: 'form-row' },
      el('label', { class: 'field' }, 'Move everything to', pick), vault,
      el('button', { type: 'submit', class: ready ? 'primary' : '', disabled: sw.busy }, sw.busy ? 'Working…' : ready ? 'Switch' : 'Preview')),
    ready ? el('div', { class: 'callout' }, sw.preview.lines.length ? [el('p', {}, 'This moves:'), el('ul', {}, sw.preview.lines.map((l) => el('li', { class: 'mono small' }, l)))] : 'Nothing to move: everything is already there.') : null,
    sw.error ? el('p', { class: 'error', role: 'alert' }, sw.error) : null);
}

function askMethods(asked) {
  const methods = ['GET', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE'];
  return asked && !methods.includes(asked) ? [...methods, asked] : methods;
}
function askView() {
  const a = (state.asks || []).find((x) => x.id === view.ask);
  const back = el('a', { class: 'back', href: '#/machines' }, '← Machines');
  if (view.answered) {
    const r = view.answered;
    return [back, el('div', { class: 'card ask granted' },
      el('div', { class: 'bar' }, dot(r.status === 'approved' ? 'ok' : null), el('h2', {}, r.status === 'approved' ? `${r.machine} has ${r.secret}` : 'Declined')),
      el('p', {}, r.status === 'approved'
        ? (r.widened ? `Grant ${r.grant} on ${r.machine} also allows this until ${when(r.expires)}; what it had before, and its expiry, are unchanged.` : `Grant ${r.grant} gives ${r.machine} ${r.var} until ${when(r.expires)}.`) + ' The agent picks it up when it retries; nothing to restart.'
        : 'The machine sees that you declined and stops asking for this for an hour.'),
      el('button', { type: 'button', class: 'primary wide', onclick: () => go('machines') }, 'Done'))];
  }
  if (!a) return [back, el('p', { class: 'empty' }, `There is no ask ${view.ask} any more: it was answered or expired more than a day ago.`)];
  const head = [back, pageHead(el('h1', {}, askWords(a)),
    `${a.kind === 'group' ? `${a.machine} holds group ${groupTitle(a.from_grant.slice(1))}` : a.kind === 'not_granted' ? 'Refused: no grant' : 'Refused: outside its grant\'s rules'} · ${ago(a.created)}${a.count > 1 ? ` · ${a.count} tries` : ''}`)];
  if (a.status !== 'pending') {
    return [...head, el('p', { class: 'callout' }, a.status === 'approved' ? `Approved ${ago(a.decided)} as grant ${a.grant}.` : a.status === 'declined' ? `Declined ${ago(a.decided)}.` : 'Expired unanswered. The machine asks again if it still needs it.')];
  }
  if (a.kind === 'group') {
    const g = groupTitle(a.from_grant.slice(1));
    const f = el('form', { class: 'card ask', id: 'ask-form' },
      el('p', {}, `${a.secret} was added to group ${g}. ${a.machine} holds the group, so approving gives it a placeholder in ${a.var}, sent only to ${a.secret}'s provider or website, with the group's expiry and limits.`),
      el('p', { class: 'muted small' }, `Declining leaves ${a.machine}'s other grants from ${g} as they are. To skip this step next time, tick “${followLabel}” on the group under Secrets.`),
      el('p', { id: 'ask-error', class: 'error', role: 'alert' }),
      el('div', { class: 'ask-actions' },
        el('button', { type: 'submit', class: 'primary wide', 'data-key': 'ask-approve' }, `Give ${a.secret} to ${a.machine}`),
        el('button', { type: 'button', class: 'wide', 'data-key': 'ask-decline', onclick: (e) => answerAsk(a, 'decline', e.currentTarget) }, 'Decline')));
    f.addEventListener('submit', (e) => { e.preventDefault(); answerAsk(a, 'approve', f.querySelector('button[type=submit]')); });
    return [...head, f];
  }
  const p = a.proposal;
  const ttls = [['15m', '15 min'], ['1h', '1 hour'], ['4h', '4 hours'], ['1d', '1 day']];
  const f = el('form', { class: 'card ask', id: 'ask-form', autocomplete: 'off' });
  const secretField = a.secret ? null : el('label', { class: 'field' }, 'Secret', el('select', { name: 'secret', required: true },
    option('', 'a secret…', ''), ...state.secrets.map((s) => option(s.name, s.name, ''))));
  const keep = p.keep ? el('p', { class: 'muted small' }, `It keeps what it has (${p.keep}) and its expiry. This adds one rule that ends by itself.`) : null;
  f.append(...[
    p.other_host ? el('p', { class: 'callout warn' }, `Its grant is for another host. This would let ${a.machine} send ${a.var} to ${p.host} as well.`) : null,
    secretField,
    el('label', { class: 'field' }, 'Host', el('input', { name: 'host', value: p.host, required: true, spellcheck: 'false', placeholder: 'api.example.com' })),
    keep,
    el('div', { class: 'field' }, el('span', {}, p.keep ? 'And allow' : 'Allow'),
      el('div', { class: 'form-row' },
        el('select', { name: 'method', 'aria-label': 'Method' }, option('', 'no method', p.method), ...askMethods(p.method).map((m) => option(m, m, p.method))),
        el('input', { name: 'path', value: p.path, spellcheck: 'false', placeholder: '/v1/exact/path', 'aria-label': 'Path' })),
      el('small', { class: 'muted' }, p.path ? 'Just this path, as the machine asked. /x/* widens it to /x and below.' : 'Name the path; /x/* means /x and below.')),
    el('div', { class: 'field' }, el('span', {}, 'For'),
      el('div', { class: 'chips-choice', role: 'radiogroup', 'aria-label': 'For' },
        ttls.map(([v, t]) => el('label', {}, el('input', { type: 'radio', name: 'ttl', value: v, checked: v === state.ask_ttl }), el('span', {}, t))))),
    el('p', { class: 'muted small' }, `A placeholder grant: ${a.machine} never gets the real value, and the grant ends by itself.`),
    el('p', { id: 'ask-error', class: 'error', role: 'alert' }),
    el('div', { class: 'ask-actions' },
      el('button', { type: 'submit', class: 'primary wide', 'data-key': 'ask-approve' }, `Approve for ${a.machine}`),
      el('button', { type: 'button', class: 'wide', 'data-key': 'ask-decline', onclick: (e) => answerAsk(a, 'decline', e.currentTarget) }, 'Decline'))].filter(Boolean));
  f.addEventListener('submit', (e) => { e.preventDefault(); answerAsk(a, 'approve', f.querySelector('button[type=submit]')); });
  return [...head, f];
}
async function answerAsk(a, action, button) {
  const f = $('#ask-form');
  const q = new URLSearchParams({ id: a.id, action });
  if (action === 'approve' && a.kind !== 'group') {
    for (const k of ['secret', 'host', 'method', 'path']) if (f.elements[k] && f.elements[k].value.trim()) q.set(k, f.elements[k].value.trim());
    q.set('ttl', (f.querySelector('input[name=ttl]:checked') || {}).value || state.ask_ttl);
  }
  button.disabled = true;
  try {
    view.answered = await post('/api/ask', q);
    await load();
  } catch (e) {
    if (e.message !== 'unauthorized') $('#ask-error').textContent = e.message;
    button.disabled = false;
  }
}

function usageView() {
  const u = audit.usage;
  const out = [pageHead(el('h1', {}, 'Request usage'))];
  if (!u?.available) return [...out, el('p', { class: 'callout warn' }, 'Usage unknown. No readable proxy history is available; missing history is not zero use.')];
  const utc = (t) => new Date(t * 1000).toISOString().replace('T', ' ').slice(0, 16) + ' UTC';
  const since = view.usageDays === 1 ? Math.floor(u.as_of / 86400) * 86400 : u.since;
  const names = [...new Set([...u.machines.map((r) => r.machine), ...(view.usageMachine ? [view.usageMachine] : [])])].sort();
  const ids = [...new Set([...u.grants.filter((r) => !view.usageMachine || r.machine === view.usageMachine).map((r) => r.grant), ...(view.usageGrant ? [view.usageGrant] : [])])].sort();
  const select = (key, label, values, change) => el('select', { 'aria-label': label, 'data-key': key, onchange: change }, values);
  out[0].lastChild.append(el('div', { class: 'bar usage-filters' },
    select('usage-days', 'Usage period', [el('option', { value: '1', selected: view.usageDays === 1 }, 'Today (UTC)'), el('option', { value: '7', selected: view.usageDays === 7 }, 'Last 7 UTC days')], (e) => { view.usageDays = Number(e.target.value); render(); }),
    select('usage-machine', 'Usage machine', [el('option', { value: '' }, 'All machines'), ...names.map((n) => el('option', { value: n, selected: n === view.usageMachine }, n))], (e) => { view.usageMachine = e.target.value; view.usageGrant = ''; render(); }),
    select('usage-grant', 'Usage grant', [el('option', { value: '' }, 'All grants'), ...ids.map((id) => el('option', { value: id, selected: id === view.usageGrant }, id))], (e) => { view.usageGrant = e.target.value; render(); })));
  out.push(el('p', { class: 'muted small' }, `From retained proxy logs${u.first ? ' since ' + utc(Math.max(since, u.first)) : ''}. Older requests aren't counted.`));
  if (u.skipped) out.push(el('p', { class: 'muted small' }, `${u.skipped} unreadable request records skipped.`));
  if (u.partial) out.push(el('p', { class: 'muted small' }, `${u.partial} unfinished request records deferred.`));
  out.push(el('p', { class: 'muted small' }, 'Grant-related requests only; outcomes can overlap.'));
  const keep = (r) => r.hour >= since && (!view.usageMachine || r.machine === view.usageMachine) && (!view.usageGrant || r.grant === view.usageGrant);
  const grantRows = u.grants.filter(keep);
  const machineRows = view.usageGrant ? grantRows : u.machines.filter(keep);
  const words = (r) => `${r.requests} requests · ${r.swapped} swapped · ${r.rejected} rejected · ${r.outside_rules} outside rules`;
  const groups = (rows, grant) => {
    const grouped = new Map();
    for (const r of rows) {
      const key = grant ? r.grant : r.machine;
      if (!grouped.has(key)) grouped.set(key, { ...r, requests: 0, swapped: 0, rejected: 0, outside_rules: 0, hours: [] });
      const total = grouped.get(key);
      for (const k of ['requests', 'swapped', 'rejected', 'outside_rules']) total[k] += r[k];
      total.hours.push(r);
    }
    return [...grouped.entries()].map(([key, r]) => {
      const g = grant && state.grants.find((g) => g.id === r.grant);
      return el('div', { class: 'row usage-group' },
        el('div', { class: 'lines' }, el('h3', {}, grant ? `${g?.secret || 'Historical grant'} · ${r.grant}` : r.machine),
          g ? el('p', { class: 'muted small' }, `Granted to ${g.machine}`) : null,
          !grant && state.machines.find((m) => m.name === r.machine)?.seen ? el('p', { class: 'muted small' }, `Last seen ${when(state.machines.find((m) => m.name === r.machine).seen)}`) : null,
          g?.used ? el('p', { class: 'muted small' }, `Last used ${when(g.used)}`) : null),
        el('p', { class: 'counts', 'data-usage-counts': key }, words(r)),
        el('details', { 'data-usage-key': (grant ? 'grant-' : 'machine-') + key },
          el('summary', { 'data-key': 'hours-' + key }, grant ? 'Hourly requests by caller (UTC)' : 'Hours with retained requests (UTC)'),
          r.hours.map((h) => el('p', { class: 'small' }, `${utc(h.hour)} · ${grant ? h.machine + ' · ' : ''}${words(h)}`))));
    });
  };
  if (!grantRows.length) out.push(el('p', { class: 'muted' }, 'No matching grant-related requests in retained history for this window.'));
  else out.push(el('div', { class: 'section-head' }, el('h2', {}, 'By machine')), el('div', { class: 'list usage' }, groups(machineRows, false)),
    el('div', { class: 'section-head' }, el('h2', {}, 'By grant')), el('div', { class: 'list usage' }, groups(grantRows, true)));
  return out;
}

function activityView() {
  let rows = audit.rows;
  if (view.fmachine) rows = rows.filter((x) => x.machine === view.fmachine);
  if (view.fgrant) rows = rows.filter((x) => x.grant === view.fgrant);
  if (view.filter === 'problems') rows = rows.filter(problemOf);
  if (view.filter === 'changes') rows = rows.filter((x) => ['issued', 'revoked', 'expired', 'released'].includes(x.event));
  const seg = el('div', { class: 'seg', role: 'group', 'aria-label': 'Show' }, [['all', 'Everything'], ['problems', 'Problems'], ['changes', 'Grant changes']].map(([v, t]) =>
    el('button', { type: 'button', 'aria-pressed': String(view.filter === v), 'data-key': 'f-' + v, onclick: () => { view.filter = v; render(); } }, t)));
  const names = [...new Set([...state.machines.map((m) => m.name), ...audit.rows.map((x) => x.machine)])].filter(Boolean).sort();
  const pick = el('select', { 'aria-label': 'Machine', 'data-key': 'f-machine', onchange: (e) => { view.fmachine = e.target.value; render(); } },
    el('option', { value: '' }, 'All machines'), names.map((n) => el('option', { value: n, selected: n === view.fmachine }, n)));
  const out = [pageHead(el('h1', {}, 'Activity'), null, seg, pick,
    view.fgrant ? el('button', { type: 'button', onclick: () => { view.fgrant = ''; render(); } }, `Grant ${view.fgrant} ✕`) : null)];
  const problems = view.filter === 'all' && !view.fgrant ? rows.filter((x) => problemOf(x) && state.now - x.time < 86400).slice(0, 5) : [];
  if (problems.length) out.push(el('div', { class: 'section-head' }, el('h2', {}, 'Needs a look')), el('div', { class: 'list events' }, problems.map(eventRow)));
  if (!rows.length) out.push(el('p', { class: 'muted' }, view.filter === 'problems' ? 'No problems. Every request a grant covered went through.' : 'Nothing here yet.'));
  let day = '';
  let list = null;
  for (const x of rows) {
    const d = new Date(x.time * 1000).toDateString();
    if (d !== day) {
      day = d;
      out.push(el('p', { class: 'day' }, d === new Date(state.now * 1000).toDateString() ? 'Today' : d));
      list = el('div', { class: 'list events' });
      out.push(list);
    }
    list.append(eventRow(x));
  }
  if (audit.total > audit.rows.length) out.push(el('p', { class: 'muted small' }, `Showing the newest ${audit.rows.length} of ${audit.total} events. vp audit on the broker has them all.`));
  return out;
}

function brokerView() {
  const b = state.backup;
  const cards = { backup: [], stores: [], oauth: [], broker: [] };
  let rows = cards.backup;
  const row = (tone, title, ...detail) => rows.push(el('div', { class: 'row' }, dot(tone), el('span', { class: 'ev-title' }, title), el('span', { class: 'detail' }, ...detail)));
  const panel = (box) => rows.push(el('div', { class: 'row panel-row' }, box));
  const last = b.ok ? `Last good backup ${ago(b.ok)}` : 'No backup has worked yet';
  if (b.state === 'failed') row('bad', 'Backup failed', `${ago(b.finished)}: `, el('span', { class: 'mono' }, b.error), `. ${last}.`);
  else if (b.state === 'stale') row('bad', 'Backups have stopped', `${last}. Check vp-backup.timer on the broker.`);
  else if (b.state === 'off') row('bad', 'Backups are off', 'On the broker, as the vp user, run ', el('code', {}, 'vp backup init'), ' and save the key it prints in your password manager.');
  else if (b.state === 'never') row('warn', 'No backup has run yet', 'vp-backup.timer runs one every hour.');
  else if (b.state === 'local') row('warn', 'Backups stay on this broker', `${last}. Set `, el('code', {}, 'VP_BACKUP_TO'), ' in /etc/vp/broker.env to another machine (', el('code', {}, 'nas:vp-backups'), ') or a bucket.');
  else row('ok', 'Backups OK', `${last} (${b.file})${b.to ? ', copied to ' + b.to : ''}.`);
  if (b.key) row('warn', 'The backup key is still on the broker', 'Save ', el('code', {}, b.key), ' in your password manager, then delete it from the broker (', el('code', {}, `sudo shred -u ${b.key}`), '). No backup made with it restores without it.');
  if (b.legacy) row('warn', 'Backups use the old backup key', 'It is P-256, which a quantum computer could break. On the broker, as the vp user, run ', el('code', {}, 'vp backup init'), ' and save the key it prints in your password manager. Keep the old key until the backups made with it have expired.');
  const u = state.update;
  if (u) {
    const auto = !u.available ? 'Automatic updates aren\'t available on this install (no pinned release key); run the install line again to upgrade.'
      : u.auto ? 'Automatic updates are on: a newer signed release is installed within a day, and rolled back by itself if the broker fails its check. Turn off: '
      : 'Automatic updates are off. Turn on: ';
    const cmd = u.available ? el('code', {}, u.auto ? 'vp update off' : 'vp update on') : null;
    const last = u.result ? ` Last update: ${u.result}${u.at ? ' (' + ago(u.at) + ')' : ''}.` : '';
    if (u.newer) row('warn', `vp ${u.version || 'broker-' + u.latest} is out`, u.available ? ['Install it now with ', el('code', {}, 'vp update'), ' on the broker. '] : '', auto, cmd, last);
    else row(u.error ? null : 'ok', u.checked ? 'vp is up to date' : 'Version not checked yet', u.error ? `Last check failed: ${u.error}. ` : '', auto, cmd, last);
  }
  const h = state.health;
  rows = cards.broker;
  if (h && h.proxy) row(h.proxy.ok ? 'ok' : 'bad', h.proxy.state === 'paused' ? 'Every grant is paused' : h.proxy.state === 'saved_not_live' ? 'Changes saved but not live' : h.proxy.ok ? 'Proxy running' : 'Proxy not up to date', h.proxy.error || (h.proxy.reloaded ? `Config reloaded ${ago(h.proxy.reloaded)}` : ''), ` · ${plural(active().length, 'active grant')}`);
  rows = cards.stores;
  const opc = h && h.op ? h.op : { connected: op.connected, error: op.error };
  row(opc.error ? 'bad' : opc.connected ? 'ok' : null, opc.connected ? '1Password connected' : '1Password not connected',
    opc.error || (opc.connected ? `${opc.vault ? 'Vault ' + opc.vault + ' · ' : ''}${plural(op.fields.length, 'field')}, ${op.fields.filter((f) => f.secret).length} added as secrets` : 'Set OP_SERVICE_ACCOUNT_TOKEN and VP_OP_VAULT in /etc/vp/broker.env.'));
  for (const s of stores().filter((s) => s.scheme !== 'op')) row(s.error ? 'bad' : 'ok', `${s.name} connected`, s.error || `${s.label}${s.active ? ' · active: new OAuth connections go here' : ''}`);
  if (stores().length > 1 && stores().some((s) => s.scheme === 'op' && s.active)) row(null, '1Password is the active store', 'New OAuth connections go there.');
  for (const s of stores().filter((s) => s.tokens)) row(null, `${s.name}: sign-in tokens go to ${s.tokens}`, `Your keys stay in ${s.label}. `, el('a', { href: '/setup' }, 'Change'));
  const away = stores().find((s) => s.active && s.unmoved);
  if (away) row('warn', `${away.unmoved === 1 ? '1 connection keeps its' : away.unmoved + ' connections keep their'} tokens elsewhere`, `New sign-ins save theirs in ${away.tokens || away.label}. `,
    el('button', { type: 'button', 'data-key': 'move-tokens', onclick: (ev) => moveTokens(ev.currentTarget) }, away.unmoved === 1 ? 'Move it there' : 'Move them there'));
  if (stores().length) panel(storeSwitch());
  rows = cards.oauth;
  for (const o of (h && h.oauth) || []) row(o.error ? 'bad' : 'ok', `${o.name}: signed in${o.login ? ' as ' + o.login : ''}`, o.error || (o.expires ? `Renews by itself; current token valid for ${dur(o.expires - state.now)}` : ''));
  const waiting = (h && h.oauth_waiting) || [];
  if (waiting.length) panel(oauthPaste(`${waiting.join(', ')} ${waiting.length === 1 ? 'waits' : 'wait'} for its sign-in. If the browser ended on a page that doesn't load, paste that page's address here.`));
  rows = cards.broker;
  if (state.broker && state.broker.settings_changed) row('warn', 'Settings changed since the broker started', '/etc/vp/broker.env is newer than the running broker, which reads it only when it starts. Restart the broker to use them.');
  row(null, 'This page', state.owner && state.owner.via === 'tailnet' ? `Signed in as ${state.owner.login} through the tailnet. ` : 'Signed in with the owner token. ', 'Machines never reach it.');
  const card = (title, list) => list.length ? [el('div', { class: 'section-head' }, el('h2', {}, title)), el('div', { class: 'list status-list' }, list)] : [];
  return [
    pageHead(el('h1', {}, 'Broker'), null,
      el('button', { type: 'button', 'data-key': 'restart', disabled: !!view.restarting, onclick: () => { view.confirm = 'restart'; render(); document.querySelector('[data-key="confirm-restart"]')?.focus(); } }, 'Restart broker…')),
    view.restarting ? el('div', { class: 'callout' }, el('p', {}, 'Restarting… this page comes back by itself once the broker answers again.')) : null,
    ...card('Backups and updates', cards.backup), ...card('Secret stores', cards.stores), ...card('OAuth connections', cards.oauth), ...card('This broker', cards.broker),
    !view.restarting && view.confirm === 'restart' ? el('div', { class: 'dialog', role: 'alertdialog', 'aria-label': 'Restart the broker' }, el('p', {}, 'Restart the broker? It reads /etc/vp/broker.env again. Machines\' requests fail for a few seconds while the proxy restarts.'),
      el('div', { class: 'bar gap-top' },
        el('button', { type: 'button', class: 'primary', 'data-key': 'confirm-restart', onclick: (e) => restartBroker(e.currentTarget) }, 'Restart'),
        el('button', { type: 'button', 'data-key': 'cancel-restart', onclick: () => { view.confirm = ''; render(); } }, 'Cancel')))
      : null];
}

async function restartBroker(button) {
  button.disabled = true;
  const before = state.broker && state.broker.started;
  try {
    await post('/api/restart', new URLSearchParams());
  } catch (e) {
    button.disabled = false;
    return report(e);
  }
  view.confirm = '';
  view.restarting = true;
  render();
  const until = Date.now() + 90000;
  while (Date.now() < until) {
    await new Promise((r) => setTimeout(r, 1000));
    const s = await api('/api/state').catch((e) => (e.message === 'unauthorized' ? 'stop' : null));
    if (s === 'stop') return;
    if (s && s.broker && s.broker.started !== before) {
      view.restarting = false;
      await loadOp().catch(() => {});
      await load().catch(report);
      return toast('The broker restarted and answers again.');
    }
  }
  view.restarting = false;
  render();
  toast('The broker did not answer within 90 seconds. On the broker, run vp restart and read what vp check says.', { bad: true });
}

const RUN_VARS = ['HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy', 'NO_PROXY', 'no_proxy', 'VP_CATALOG', 'VP_TOKEN',
  'NODE_USE_ENV_PROXY', 'NODE_EXTRA_CA_CERTS', 'DENO_CERT', 'SSL_CERT_FILE', 'REQUESTS_CA_BUNDLE',
  'CURL_CA_BUNDLE', 'GIT_SSL_CAINFO', 'AWS_CA_BUNDLE', 'CODEX_CA_CERTIFICATE'];
const SHELL_VARS = ['_', 'BASHOPTS', 'BASH_VERSINFO', 'EUID', 'PPID', 'SHELLOPTS', 'UID'];
const HIJACK_VARS = ['PATH', 'HOME', 'SHELL', 'ENV', 'BASH_ENV', 'BASH_LOADABLES_PATH', 'BASH_XTRACEFD', 'BASH_COMPAT',
  'PROMPT_COMMAND', 'PS1', 'PS2', 'PS3', 'PS4', 'IFS', 'CDPATH', 'FPATH', 'ZDOTDIR', 'HISTFILE', 'INPUTRC',
  'GLOBIGNORE', 'EXECIGNORE', 'EDITOR', 'VISUAL', 'FCEDIT', 'PAGER', 'MANPAGER', 'BROWSER', 'LESSOPEN',
  'LESSCLOSE', 'SUDO_ASKPASS', 'SSH_ASKPASS', 'SSH_ASKPASS_REQUIRE', 'SSH_AUTH_SOCK', 'GCONV_PATH', 'LOCPATH',
  'NLSPATH', 'HOSTALIASES', 'RES_OPTIONS', 'LOCALDOMAIN', 'GLIBC_TUNABLES', 'NODE_OPTIONS', 'NODE_PATH',
  'NODE_REPL_EXTERNAL_MODULE', 'NODE_TLS_REJECT_UNAUTHORIZED', 'ELECTRON_RUN_AS_NODE', 'DENO_DIR',
  'DENO_TLS_CA_STORE', 'JAVA_TOOL_OPTIONS', '_JAVA_OPTIONS', 'JDK_JAVA_OPTIONS', 'JAVA_OPTS', 'JAVA_HOME',
  'CLASSPATH', 'MAVEN_OPTS', 'GRADLE_OPTS', 'GRADLE_USER_HOME', 'SBT_OPTS', 'GEM_HOME', 'GEM_PATH',
  'BUNDLE_GEMFILE', 'PHPRC', 'PHP_INI_SCAN_DIR', 'GOFLAGS', 'GOTOOLCHAIN', 'GOROOT', 'GOPATH', 'GOENV',
  'GOEXPERIMENT', 'GODEBUG', 'GOINSECURE', 'GONOSUMDB', 'GONOSUMCHECK', 'GOSUMDB', 'GOPRIVATE', 'GONOPROXY',
  'RUSTC', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER', 'RUSTDOC', 'RUSTFLAGS', 'RUSTDOCFLAGS', 'RUSTUP_HOME',
  'RUSTUP_TOOLCHAIN', 'CARGO_HOME', 'CARGO_BUILD_RUSTC', 'CARGO_BUILD_RUSTC_WRAPPER', 'CARGO_BUILD_RUSTFLAGS',
  'CARGO_HTTP_CAINFO', 'CC', 'CXX', 'AR', 'LD', 'CFLAGS', 'CXXFLAGS', 'CPPFLAGS', 'LDFLAGS', 'MAKE',
  'MAKEFLAGS', 'YARN_RC_FILENAME', 'PIP_CONFIG_FILE', 'PIP_CERT', 'PIP_TRUSTED_HOST', 'UV_CONFIG_FILE',
  'UV_INSECURE_HOST', 'SSL_CERT_DIR', 'SSLKEYLOGFILE', 'OPENSSL_CONF', 'OPENSSL_MODULES', 'OPENSSL_ENGINES',
  'CURL_HOME', 'WGETRC', 'NETRC', 'GRPC_DEFAULT_SSL_ROOTS_FILE_PATH', 'HTTPLIB2_CA_CERTS', 'NIX_SSL_CERT_FILE',
  'SOCKS_SERVER', 'SOCKS5_SERVER', 'KUBECONFIG', 'DOCKER_HOST', 'DOCKER_CONFIG', 'DOCKER_CERT_PATH',
  'AWS_CONFIG_FILE', 'AWS_SHARED_CREDENTIALS_FILE', 'AWS_ENDPOINT_URL', 'BOTO_CONFIG', 'CLOUDSDK_CONFIG',
  'GNUPGHOME'];
const HIJACK_PREFIXES = ['LD_', 'DYLD_', 'GIT_', 'PYTHON', 'PERL', 'RUBY', 'CGO_', 'NPM_CONFIG_', 'XDG_', 'AWS_ENDPOINT_URL_',
  'BASH_FUNC_'];
const hijacks = (name) => { const up = name.toUpperCase(); return HIJACK_VARS.includes(up) || HIJACK_PREFIXES.some((p) => up.startsWith(p)) || up.endsWith('_PROXY'); };
const PASSTHROUGH_SUFFIXES = ['_KEY', '_TOKEN', '_SECRET', '_PASSWORD'];
const PASSTHROUGH_NAMES = ['PIP_INDEX_URL', 'PIP_EXTRA_INDEX_URL', 'UV_INDEX_URL', 'UV_EXTRA_INDEX_URL', 'UV_DEFAULT_INDEX', 'GOPROXY'];
const passthroughProblem = (name) => (PASSTHROUGH_NAMES.includes(name.toUpperCase()) || PASSTHROUGH_SUFFIXES.some((s) => name.length > s.length && name.toUpperCase().endsWith(s))) ? ''
  : `${name} would hold the real value, and only names shaped like a credential may: ending in _KEY, _TOKEN, _SECRET or _PASSWORD, or a package index URL (${PASSTHROUGH_NAMES.join(', ')}). A program may run, load or trust what any other variable holds, so the real value could run as code. Use such a name, or, only if every program on the machine reads ${name} as nothing but a credential, grant it on the broker with vp grant --unsafe-passthrough-name`;
const fallbackVar = (secret) => secret.toUpperCase().replace(/-/g, '_');
function varProblem(name) {
  if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(name) || name.length > 128) return `${JSON.stringify(name)} is not a valid variable name: use letters, digits and _, not starting with a digit, such as STRIPE_SECRET_KEY`;
  if (SHELL_VARS.includes(name)) return `${name} is one bash sets itself, so programs started from bash never see the grant's value; pick another variable name`;
  if (RUN_VARS.includes(name) || name.startsWith('VP_')) return `${name} is set by vp run itself (the proxy, its CA and vp's own VP_* variables); pick another variable name`;
  if (hijacks(name)) return `${name} changes what a program runs, loads or trusts, or where it connects (shell, loader, runtime, compiler, git, TLS or proxy settings), so a secret's value doesn't belong in it; pick another variable name`;
  return '';
}

const stores = () => (state && state.health && state.health.stores) || [];
const storeName = (scheme) => (stores().find((s) => s.scheme === scheme) || {}).name || (scheme === 'op' || !scheme ? '1Password' : scheme);
const storesWord = () => (stores().length > 1 ? 'a secret store' : storeName(stores()[0] && stores()[0].scheme));
const form = () => $('#grant-form').elements;
const preset = () => state.providers.find((p) => p.name === form().provider.value);
function option(value, label, selected) {
  return el('option', { value, selected: value === selected }, label);
}
function fillSelect(sel, groups) {
  const cur = sel.value;
  sel.replaceChildren(...groups.filter(([, opts]) => opts.length).map(([label, opts]) => {
    const items = opts.map(([v, t]) => option(v, t, cur));
    return label ? el('optgroup', { label }, items) : items;
  }).flat());
  if ([...sel.options].some((o) => o.value === cur)) sel.value = cur;
}
const items = () => entries().filter((e) => grantable(e).length).map((e) => ({ key: e.key, title: e.title, secrets: grantable(e) }));
const teamPicked = () => (state.groups || []).find((g) => 'g:' + g.name === form().secret.value) || null;
function picked() {
  const v = form().secret.value;
  if (v.startsWith('g:')) return (teamPicked() || { members: [] }).members;
  if (v.startsWith('i:')) return (items().find((i) => i.key === v.slice(2)) || { secrets: [] }).secrets;
  if (v.startsWith('s:')) return [v.slice(2)];
  return [];
}
function secretName() {
  const f = form();
  if (f.secret.value.startsWith('i:')) return (items().find((i) => i.key === f.secret.value.slice(2)) || {}).title || '';
  return f.secret.value.slice(2);
}
const cookieLike = (names) => names.length > 0 && names.every((n) => /cookie|session/i.test(n));
const websites = {};
function website() {
  const first = picked()[0];
  if (!first) return '';
  if (!(first in websites)) {
    websites[first] = null;
    api('/api/website?secret=' + encodeURIComponent(first)).then((r) => { websites[first] = r.host || ''; syncSheet(); }).catch(() => { websites[first] = ''; syncSheet(); });
  }
  return websites[first] || '';
}
function guessPreset() {
  const f = form();
  if (f.provider.dataset.touched) return;
  const words = secretName().toLowerCase().split(/[^a-z0-9]+/);
  const p = state.providers.find((p) => words.includes(p.name));
  f.provider.value = p ? p.name : '';
}
function fillSheet() {
  const f = form();
  fillSelect(f.machine, [[null, [['', 'a machine…'], ...state.machines.map((m) => [m.name, m.name])]]]);
  if (!f.machine.value && state.machines.length === 1) f.machine.value = state.machines[0].name;
  fillSelect(f.secret, [
    [null, [['', 'an entry…']]],
    ['Groups', (state.groups || []).filter((g) => g.members.length).map((g) => ['g:' + g.name, `Group ${g.title}`])],
    ['Entries', items().map((i) => ['i:' + i.key, i.title])],
  ]);
  if (!f.provider.options.length) {
    fillSelect(f.provider, [[null, [['', 'Custom host and rules']]], ['Provider preset', state.providers.map((p) => [p.name, `${cap(p.name)} preset`])]]);
  }
}
function openSheet(pick, fromLink = '') {
  if (pick.secret && pick.secret.startsWith('s:')) { const e = entryOf(pick.secret.slice(2)); pick = { ...pick, secret: e ? 'i:' + e.key : '' }; }
  view.sheetFixed = fromLink ? {} : { machine: !!pick.machine, secret: !!pick.secret };
  const gf = $('#grant-form');
  gf.reset();
  delete gf.elements.provider.dataset.touched;
  view.menu = '';
  fillSheet();
  const f = form();
  for (const [k, v] of Object.entries(pick)) if (v) f[k].value = v;
  guessPreset();
  $('#rules').open = false;
  delete $('#rules').dataset.opened;
  $('#grant-error').textContent = '';
  const link = $('#from-link');
  link.hidden = !fromLink;
  link.textContent = fromLink;
  $('#granted').hidden = true;
  gf.hidden = false;
  $('#sheet').hidden = false;
  syncSheet();
  (f.machine.value ? (f.secret.value ? gf.querySelector('button[type=submit]') : f.secret) : f.machine).focus();
}
function closeSheet() {
  $('#sheet').hidden = true;
}
function sheetHead() {
  const f = form();
  const fixed = view.sheetFixed || {};
  f.machine.closest('label').hidden = !!fixed.machine;
  f.secret.closest('label').hidden = !!fixed.secret;
  $('.sentence').hidden = !!(fixed.machine && fixed.secret);
  const team = teamPicked();
  const name = team ? team.title : secretName() || 'an entry';
  const shown = fixed.secret ? name : fixed.machine ? f.machine.value : '';
  $('#give-word').replaceChildren('Give', shown ? el('strong', {}, ' ' + shown) : '');
  const what = !fixed.secret ? 'an entry' : team ? `group ${team.title}` : name;
  $('#sheet-title').textContent = `Grant ${what}${fixed.machine ? ' to ' + f.machine.value : ''}`;
}
function syncSheet() {
  sheetHead();
  const f = form();
  const team = teamPicked();
  $('#rules').hidden = !!team;
  $('#mode-switch').hidden = !!team;
  if (team) {
    const machine = f.machine.value || 'the machine';
    f.mode.value = 'proxy';
    f.host.required = false;
    f.var.setCustomValidity('');
    $('#real-warning').hidden = true;
    $('#read-only-field').hidden = false;
    $('#summary').replaceChildren();
    const submit = $('#grant-form button[type=submit]');
    submit.className = 'primary wide';
    submit.textContent = `Grant group ${team.title} to ${machine}`;
    return;
  }
  const real = f.mode.value === 'passthrough';
  const p = preset();
  const machine = f.machine.value || 'the machine';
  const group = f.secret.value.startsWith('i:') ? picked() : null;
  const secret = group ? secretName() : f.secret.value.slice(2);
  const site = p ? '' : website();
  const cookie = cookieLike(picked());
  const variable = f.var.value.trim() || (!real && p ? p.var : fallbackVar(secret || 'SECRET_NAME'));
  f.var.placeholder = !real && p ? p.var : fallbackVar(secret || 'SECRET_NAME');
  f.var.closest('label').hidden = !!group;
  const variables = group ? (group.length === 1 && !real && p ? [p.var] : group.map(fallbackVar)) : [variable];
  const problem = f.secret.value ? variables.map((v) => varProblem(v) || (real ? passthroughProblem(v) : '')).find(Boolean) || '' : '';
  f.var.setCustomValidity(problem && f.var.value.trim() ? problem : '');
  f.provider.closest('label').hidden = real;
  f.host.closest('label').hidden = real;
  $('#custom-rules').hidden = real || !!p;
  $('#header-field').hidden = real;
  $('#read-only-field').hidden = real || !p;
  f.host.required = !real && !p && !site;
  f.host.placeholder = p ? p.host : site || 'api.example.com';
  f.header.placeholder = p ? p.placement.replace(/ header$/, '') : cookie ? 'Cookie' : 'Authorization';

  const summary = $('#summary');
  if (!f.secret.value) {
    summary.replaceChildren();
  } else if (problem) {
    summary.replaceChildren(el('span', {}, problem + (f.var.value.trim() || group ? '.' : `. Name the variable programs read under Advanced, Variable.`)));
  } else if (real) {
    summary.replaceChildren(el('span', {}, `${machine} gets the real ${group ? 'values' : 'value'} in `, el('span', { class: 'mono' }, variables.join(', ')), '.'),
      el('span', { class: 'muted small' }, 'Use this only for secrets a program uses itself, such as webhook or signing secrets. API keys work better as placeholders.'));
  } else {
    const host = f.host.value.trim() || (p && p.host) || site;
    let rules;
    if (p) rules = `${cap(p.name)}${f.read_only.checked ? ' read-only' : ' preset'}: ` + rulesWords(host, f.read_only.checked ? p.read_only : p.rules);
    else {
      const ms = [...document.querySelectorAll('#grant-form input[name=method]:checked')].map((m) => m.value);
      const ps = f.paths.value.split('\n').map((s) => s.trim()).filter(Boolean);
      const header = f.header.value.trim() || (cookie ? 'Cookie' : 'Authorization');
      if (!host && websites[picked()[0]] === '' && !$('#rules').dataset.opened) {
        $('#rules').open = true;
        $('#rules').dataset.opened = '1';
      }
      rules = host ? rulesWords(host, `${ms.length ? ms.join(',') : '*'} ${ps.length ? ps.join(',') : '*'}`) + `, in the ${header} header` + (site && !f.host.value.trim() ? ", the website saved in its item" : '')
        : `No site to send it to: ${secretName() || 'this secret'} names no website. Name the host it is for under Advanced, Host.`;
    }
    const login = !p && site && !cookie;
    summary.replaceChildren(...[
      el('span', {}, `Programs on ${machine} get ${group ? 'placeholders' : 'a placeholder'} in `, el('span', { class: 'mono' }, variables.join(', ')), `. The broker swaps in the real ${group ? 'values' : 'value'} only on requests these rules allow.`),
      el('span', { class: 'muted small' }, rules),
      login ? el('span', { class: 'muted small' }, `If ${site} is a website with no API, a placeholder only helps where a program sends it in a header. To let an agent browse it signed in, sign in yourself, save the session cookie in this item as a password field, and grant that field: it goes out in the Cookie header.`) : null].filter(Boolean));
  }
  const warn = $('#real-warning');
  warn.hidden = !real;
  warn.textContent = `Root on ${machine} can read the real value. Revoking stops new copies but doesn't take this one back; if ${machine} is compromised, rotate the secret in 1Password.`;
  $('#mode-switch').textContent = real ? 'Use a placeholder instead' : 'Hand over the real value instead…';
  const submit = $('#grant-form button[type=submit]');
  submit.className = (real ? 'danger' : 'primary') + ' wide';
  submit.textContent = real ? `Give ${machine} the real value` : `Grant ${secret || 'the secret'} to ${machine}`;
}

async function createGrant(ev) {
  ev.preventDefault();
  const gf = ev.currentTarget;
  const f = gf.elements;
  const button = gf.querySelector('button[type=submit]');
  $('#grant-error').textContent = '';
  button.disabled = true;
  try {
    let secret = f.secret.value.slice(2);
    const team = teamPicked();
    const group = f.secret.value.startsWith('i:') ? picked() : null;
    const q = team ? new URLSearchParams({ machine: f.machine.value, ttl: f.ttl.value, group: team.name }) : new URLSearchParams({ machine: f.machine.value, mode: f.mode.value, ttl: f.ttl.value, var: group ? '' : f.var.value.trim() });
    if (team && f.read_only.checked) q.set('read_only', '1');
    for (const s of team ? [] : group || [secret]) q.append('secret', s);
    if (!team && f.mode.value === 'proxy') {
      q.set('host', f.host.value.trim());
      q.set('header', f.header.value.trim() || (cookieLike(group || [secret]) && !preset() ? 'Cookie' : ''));
      if (preset()) {
        q.set('provider', preset().name);
        if (f.read_only.checked) q.set('read_only', '1');
      } else {
        for (const m of gf.querySelectorAll('input[name=method]:checked')) q.append('method', m.value);
        for (const p of f.paths.value.split('\n').map((s) => s.trim()).filter(Boolean)) q.append('path', p);
      }
    }
    const g = await post('/api/grant', q);
    gf.hidden = true;
    const done = $('#granted');
    done.hidden = false;
    done.replaceChildren(el('div', { class: 'granted' },
      el('div', { class: 'bar' }, dot('ok'), el('h2', {}, `${g.machine} has ${g.grants.map((x) => x.secret).join(', ')}`)),
      el('p', {}, g.mode === 'passthrough'
        ? `The next vp run on ${g.machine} gets the real ${g.grants.length > 1 ? 'values' : 'value'} in ${g.grants.map((x) => x.var).join(', ')}.`
        : `Programs started with vp run on ${g.machine} now get ${g.grants.length > 1 ? 'placeholders' : 'a placeholder'} in ${g.grants.map((x) => x.var).join(', ')}, swapped on ${[...new Set(g.grants.map((x) => x.host))].join(', ')}. Already running? Restart them.`),
      ...g.grants.filter((x) => x.replaces).map((x) => el('p', { class: 'muted' }, `It replaces grant ${x.replaces} for ${x.var}, which is revoked: its placeholder stopped working.`)),
      el('div', { class: 'bar' },
        el('button', { type: 'button', onclick: () => openSheet({ machine: g.machine }) }, 'Grant another'),
        el('button', { type: 'button', class: 'primary', onclick: closeSheet }, 'Done'))));
    done.querySelector('button.primary').focus();
    await load();
  } catch (e) {
    if (e.message !== 'unauthorized') $('#grant-error').textContent = e.message;
    await load().catch(report);
  } finally {
    button.disabled = false;
  }
}

async function loadOp() {
  op = await api('/api/op');
}
async function load() {
  state = await api('/api/state');
  audit = await api('/api/audit').catch((e) => { audit = { rows: [], total: 0 }; render(); throw e; });
  $('#nav').hidden = false;
  if (!$('#sheet').hidden && !$('#grant-form').hidden) { fillSheet(); syncSheet(); }
  render();
}

function showLogin(msg = '') {
  $('#app').hidden = true;
  $('#nav').hidden = true;
  $('#health').hidden = true;
  $('#login').hidden = false;
  $('#login-error').textContent = msg;
  $('#token').focus();
}

async function start() {
  $('#login').hidden = true;
  $('#app').hidden = false;
  try {
    await loadOp().catch((e) => { if (e.message === 'unauthorized') throw e; report(e); });
    await load();
  } catch (e) {
    return report(e);
  }
  if (pendingGrant && pendingGrant.connected) {
    const name = pendingGrant.connected;
    pendingGrant = null;
    if (state.secrets.some((s) => s.name === name)) openConnected(name);
  } else if (pendingGrant) {
    const { machine, secret } = pendingGrant;
    pendingGrant = null;
    const known = state.secrets.some((s) => s.name === secret);
    openSheet({ machine: state.machines.some((m) => m.name === machine) ? machine : '', secret: known ? 's:' + secret : '' }, !secret ? '' :
      `Opened from a grant link for ${secret} on ${machine || 'a machine'}, such as one vp run printed there. Only the machine and the secret come from the link; check them, then grant or close.` +
      (!known ? ` There is no secret named ${secret}; pick one.` : ''));
  }
}

function applyTheme(theme) {
  document.documentElement.classList.toggle('dark', theme === 'dark');
  document.documentElement.classList.toggle('light', theme === 'light');
  for (const b of document.querySelectorAll('[data-theme]')) b.setAttribute('aria-pressed', String(b.dataset.theme === theme));
}
function shellControls() {
  applyTheme(localStorage.getItem(THEME_KEY) || '');
  const side = $('#side'), toggle = $('#side-toggle'), owner = $('#owner'), menu = $('#owner-menu');
  const drawer = (open) => { side.classList.toggle('open', open); toggle.setAttribute('aria-expanded', String(open)); };
  const ownerMenu = (open) => { menu.hidden = !open; owner.setAttribute('aria-expanded', String(open)); };
  toggle.addEventListener('click', () => drawer(!side.classList.contains('open')));
  owner.addEventListener('click', () => ownerMenu(menu.hidden));
  for (const b of document.querySelectorAll('[data-theme]')) b.addEventListener('click', () => { localStorage.setItem(THEME_KEY, b.dataset.theme); applyTheme(b.dataset.theme); });
  $('#sign-out').addEventListener('click', () => { ownerMenu(false); drawer(false); localStorage.removeItem(KEY); token = ''; showLogin('Signed out.'); });
  document.addEventListener('click', (e) => {
    if (!menu.hidden && !e.target.closest('.owner-wrap')) ownerMenu(false);
    if (side.classList.contains('open') && !e.target.closest('#side')) drawer(false);
  });
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape') { ownerMenu(false); drawer(false); } });
  window.addEventListener('hashchange', () => drawer(false));
}

function takeToken() {
  const m = location.hash.match(/token=([0-9a-fA-F]+)/);
  if (!m) return false;
  localStorage.setItem(KEY, m[1]);
  history.replaceState(null, '', location.pathname + location.search);
  return true;
}

document.addEventListener('DOMContentLoaded', () => {
  $('#host').textContent = location.host;
  shellControls();
  takeToken();
  if (location.pathname === '/grant') {
    const q = new URLSearchParams(location.search);
    pendingGrant = { machine: q.get('machine') || '', secret: q.get('secret') || '', connected: q.get('connected') || '' };
    history.replaceState(null, '', pendingGrant.connected ? '/#/secrets' : '/#/machines');
  }
  if (location.pathname === '/ask') {
    const id = new URLSearchParams(location.search).get('id') || '';
    history.replaceState(null, '', '/#/ask/' + encodeURIComponent(id));
  }
  token = localStorage.getItem(KEY) || '';
  const setup = location.pathname === '/setup';
  $('#login').addEventListener('submit', (e) => {
    e.preventDefault();
    token = $('#token').value.trim();
    localStorage.setItem(KEY, token);
    $('#token').value = '';
    if (setup) setupStart(); else start();
  });
  if (setup) return setupStart();
  const gf = $('#grant-form');
  gf.addEventListener('change', (e) => {
    if (e.target.name === 'provider') e.target.dataset.touched = '1';
    if (e.target.name === 'secret') guessPreset();
    syncSheet();
  });
  gf.addEventListener('input', syncSheet);
  gf.addEventListener('submit', createGrant);
  gf.addEventListener('invalid', (e) => {
    const rules = e.target.closest('details');
    if (!rules || rules.open) return;
    rules.open = true;
    e.target.focus();
    $('#grant-error').textContent = `${e.target.closest('label').firstChild.textContent.trim()}: ${e.target.validationMessage}`;
  }, true);
  $('#mode-switch').addEventListener('click', () => {
    const f = form();
    f.mode.value = f.mode.value === 'proxy' ? 'passthrough' : 'proxy';
    syncSheet();
  });
  for (const c of document.querySelectorAll('[data-close]')) c.addEventListener('click', closeSheet);
  document.addEventListener('keydown', (e) => {
    if (e.key !== 'Escape') return;
    if (!$('#sheet').hidden) closeSheet();
    else if (view.menu) { view.menu = ''; render(); }
    else if (view.revoking || view.confirm || view.secretRevoke) { view.revoking = null; view.confirm = ''; view.secretRevoke = ''; view.selected.clear(); render(); }
  });
  document.addEventListener('click', (e) => { if (view.menu && !e.target.closest('.menu-wrap')) { view.menu = ''; render(); } });
  window.addEventListener('hashchange', () => { if (takeToken()) { token = localStorage.getItem(KEY); start(); } route(); });
  route();
  setInterval(() => { if (!document.hidden && !$('#app').hidden && view.menu === '' && view.tab !== 'ask' && !view.restarting) load().catch(report); }, 15000);
  start();
});
