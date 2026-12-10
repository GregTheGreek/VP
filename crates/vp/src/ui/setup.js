'use strict';

const STEP_NAMES = {
  keys: 'Your keys',
  network: 'Network',
  machine: 'Pair a machine',
  request: 'First request',
};
const TRIES = {
  anthropic: (v) => `curl -sS https://api.anthropic.com/v1/models -H "x-api-key: $${v}" -H "anthropic-version: 2023-06-01"`,
  openai: (v) => `curl -sS https://api.openai.com/v1/models -H "Authorization: Bearer $${v}"`,
  github: (v) => `curl -sS https://api.github.com/user -H "Authorization: Bearer $${v}"`,
};
const wiz = { data: null, state: null, at: '', auto: true, added: null, store: '' };

async function setupLoad() {
  wiz.data = await api('/api/setup');
  wiz.state = await api('/api/state');
  if (wiz.auto || !wiz.data.steps.some((s) => s.id === wiz.at)) wiz.at = wiz.data.next || 'done';
  setupRender();
}

async function setupStart() {
  $('#login').hidden = true;
  $('#app').hidden = false;
  $('#app').className = 'setup';
  document.title = 'vp · set up';
  try {
    await setupLoad();
  } catch (e) {
    return report(e);
  }
  if (!wiz.timer) {
    wiz.timer = setInterval(() => {
      if (document.querySelector('.wizard .spinner') && !document.hidden) setupLoad().catch(report);
    }, 3000);
  }
}

function heading(title, ...intro) {
  return [el('h1', {}, title), intro.length ? el('p', { class: 'muted' }, ...intro) : null];
}

function stepForm(parts, label, send, extra = null) {
  const err = el('p', { class: 'error', role: 'alert' });
  return el('form', { class: 'card wizard-step', autocomplete: 'off', onsubmit: async (ev) => {
    ev.preventDefault();
    const button = ev.submitter || ev.currentTarget.querySelector('button[type=submit]');
    err.textContent = '';
    button.disabled = true;
    try {
      if ((await send(ev.currentTarget.elements)) !== true) wiz.auto = true;
      await setupLoad();
    } catch (e) {
      button.disabled = false;
      if (e.message !== 'unauthorized') err.textContent = e.message;
    }
  } }, parts, err, el('div', { class: 'bar actions' }, extra, el('span', { class: 'grow' }), label ? el('button', { type: 'submit', class: 'primary' }, label) : null));
}

function choice(name, value, checked, title, detail) {
  return el('label', { class: 'option' }, el('input', { type: 'radio', name, value, checked }),
    el('span', { class: 'lines' }, el('strong', {}, title), detail ? el('span', { class: 'muted small' }, detail) : null));
}

function doneNote(text) {
  return el('p', { class: 'callout ok' }, dot('ok'), ' ', text);
}

function storeFields(s) {
  const pick = wiz.choose && wiz.choose.store === s.scheme ? wiz.choose : null;
  const typed = (k, v) => (pick && k in pick.values ? pick.values[k] : v);
  const found = s.scheme === 'aws' ? 'empty: found from this broker' : 'empty: found from the token';
  return s.fields.map((x) => el('label', { class: 'field' }, x.key + (x.optional ? ' (optional)' : ''),
    pick && pick.choose === x.key
      ? el('select', { name: x.key, required: true }, pick.choices.map((c) => el('option', { value: c.value }, c.label === c.value ? c.value : `${c.label} (${c.value})`)))
      : el('input', x.secret
        ? { name: x.key, type: 'password', autocomplete: 'off', spellcheck: 'false', value: typed(x.key, ''), placeholder: x.set ? 'saved: leave empty to keep' : '', required: !x.optional && !x.set }
        : { name: x.key, value: typed(x.key, x.value), spellcheck: 'false', placeholder: x.auto ? found : '', required: !x.optional && !x.auto })));
}

function keysStep(d) {
  const secrets = wiz.state.secrets;
  const intro = heading('Your keys', 'vp hands out placeholders, never your real keys. Connect the password manager that holds your keys: the broker adds every key in it.');
  const have = secrets.length ? doneNote(`The broker has ${plural(secrets.length, 'secret')}: ${secrets.map((s) => s.name).join(', ')}.`) : null;
  const next = secrets.length ? el('button', { type: 'button', class: 'primary', onclick: () => { wiz.auto = true; wiz.at = ''; setupLoad().catch(report); } }, 'Continue') : null;
  const s = d.stores.find((x) => x.scheme === wiz.store) || d.stores.find((x) => x.connected) || d.stores[0];
  const pick = el('div', { class: 'options compact', role: 'radiogroup', 'aria-label': 'Password manager' }, d.stores.map((x) =>
    el('label', { class: 'option' }, el('input', { type: 'radio', name: 'store', value: x.scheme, checked: x === s, onchange: () => { wiz.store = x.scheme; setupRender(); } }),
      el('span', { class: 'lines' }, el('strong', {}, x.name), x.connected ? el('span', { class: 'small ok-text' }, 'Connected') : null))));
  const parts = [intro, have, pick];
  if (s.installer) {
    parts.push(el('p', { class: 'callout' }, `${s.name} is set in /etc/vp/broker.env by the installer. Change it by running the install line again with --store ${s.scheme}.`));
  } else {
    if (wiz.choose && wiz.choose.store === s.scheme) parts.push(el('p', { class: 'callout' }, `The token reaches more than one ${wiz.choose.noun}. Pick the one that holds your keys.`));
    parts.push(storeFields(s), el('p', { class: 'muted small' }, 'The broker checks the connection before it saves anything. Tokens stay on the broker, readable only by its service user.'));
  }
  const store = !s.installer ? stepForm(parts, s.connected ? 'Save' : 'Connect', (f) => {
    const q = new URLSearchParams({ store: s.scheme });
    for (const x of s.fields) if (!(x.secret && x.set && !f[x.key].value)) q.set(x.key, f[x.key].value.trim());
    return post('/api/setup/store', q).then((r) => {
      wiz.choose = r.choose ? { ...r, values: Object.fromEntries(s.fields.map((x) => [x.key, f[x.key].value])) } : null;
      return true;
    });
  }, next) : el('div', { class: 'card wizard-step' }, parts, el('div', { class: 'bar actions' }, el('span', { class: 'grow' }), next));
  if (!s.connected) return store;
  const mine = secrets.length ? `Every key in ${s.name} is a secret here, named after its item and field. Keys you save there later are added within a minute.` : `${s.name} has no key the broker can add yet. Save one there; the broker adds it within a minute.`;
  return [store, el('div', { class: 'card wizard-step' },
    el('h2', {}, `Keys from ${s.name}`),
    el('p', {}, mine),
    el('p', { class: 'muted small' }, `The broker keeps only references; the values stay in ${s.name}. No machine can use a key until you grant it.`))];
}

function networkStep(d) {
  const n = d.network;
  const ts = n.tailscale.ips.length ? `Tailscale is connected here (${n.tailscale.ips.join(', ')}).` : 'Tailscale is not connected on this broker.';
  const about = {
    tailnet: [doneNote(`Machines reach this broker over your tailnet at ${n.address}.`),
      el('p', {}, n.owner ? `From your other devices you sign in to this page as ${n.owner} through the tailnet.` : 'Sign in to this page with the owner token.')],
    local: [el('p', { class: 'callout' }, `Only this computer reaches the broker (${n.address}): there was no connected tailnet when it was installed. That is enough to try vp here.`),
      el('p', {}, 'To serve other machines, connect Tailscale, then run the install line again: it picks the tailnet by itself. Or run it with --network public or --network private.')],
    public: [el('p', { class: 'callout warn' }, `No tailnet: machines reach this broker over the internet at ${n.address}. Both ports take TLS only and every machine needs its own token, but anyone can see they are there.`),
      el('p', {}, 'To use Tailscale instead: connect it, then run the install line again.')],
    private: [el('p', { class: 'callout warn' }, `No tailnet: machines reach this broker at ${n.address} on this network only, over plain HTTP.`),
      el('p', {}, 'To use Tailscale instead: connect it, then run the install line again.')],
  }[n.kind];
  return stepForm([heading('Network', 'Where the machines that use vp find this broker.'), about, el('p', { class: 'muted small' }, ts)],
    'Continue', () => post('/api/setup/network', new URLSearchParams()));
}

function until(t) {
  return new Date(t).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
}

async function pairAgain(name, button) {
  button.disabled = true;
  try {
    const r = await post('/api/machine/code', new URLSearchParams({ name }));
    wiz.added = { machine: name, install: r.install, until: Date.now() + 3600e3 };
    wiz.auto = false;
    await setupLoad();
  } catch (e) {
    button.disabled = false;
    report(e);
  }
}

function pairing(n, added, m) {
  const name = added.machine;
  const code = (added.install.match(/vpe_[0-9a-f]+/) || [''])[0];
  const other = el('button', { type: 'button', class: 'link', onclick: () => { wiz.added = null; setupRender(); } }, 'Pair a different machine');
  if (m && m.token === 'enrolled') {
    return el('div', { class: 'card wizard-step' }, heading(`${name} is paired`),
      doneNote(`${name} enrolled with this broker and has its own machine token.`),
      el('p', {}, `It has no keys yet. Next, choose a key to give it; ${name} gets a placeholder, never the key itself.`),
      el('div', { class: 'bar actions' }, other, el('span', { class: 'grow' }),
        el('button', { type: 'button', class: 'primary', onclick: () => { wiz.auto = true; wiz.at = ''; wiz.added = null; setupLoad().catch(report); } }, 'Next: give it a key')));
  }
  if (m && m.token === 'expired') {
    return el('div', { class: 'card wizard-step' }, heading(`Pair ${name}`),
      el('p', { class: 'callout warn' }, `The pairing code expired before ${name} used it. Get a new one; the old one no longer works.`),
      el('div', { class: 'bar actions' }, other, el('span', { class: 'grow' }),
        el('button', { type: 'button', class: 'primary', onclick: (e) => pairAgain(name, e.currentTarget) }, 'Get a new code')));
  }
  const wait = el('p', { class: 'bar muted' }, el('span', { class: 'spinner', 'aria-hidden': 'true' }), `Waiting for ${name} to pair. This page moves on by itself.`);
  if (n.kind === 'local') {
    return el('div', { class: 'card wizard-step' }, heading('Pair this computer', 'Only this computer reaches the broker, so the machine is this computer.'),
      el('ol', { class: 'howto' },
        el('li', {}, el('p', {}, `In a terminal on this computer, as the user your agents run as, run this before ${until(added.until)}:`), cmd(`vp enroll ${code}`)),
        el('li', {}, el('p', {}, `It prints “enrolled: this is machine ${name}”.`))),
      wait, el('div', { class: 'bar actions' }, other));
  }
  const steps = n.pair
    ? [el('li', {}, el('p', {}, el('strong', {}, `On ${name}`), ', open a terminal and run:'), cmd(n.pair),
        el('p', { class: 'muted small' }, 'It downloads vp from this broker and installs it, which may ask for your password for sudo. Run it yourself, not through an agent: it asks for a code next.')),
      el('li', {}, el('p', {}, `When it asks for the pairing code, type this one. It works once, only from ${name}, until ${until(added.until)}:`), cmd(code))]
    : [el('li', {}, el('p', {}, el('strong', {}, `On ${name}`), `, open a terminal and run this before ${until(added.until)}. Its code works once, only from ${name}:`), cmd(added.install))];
  steps.push(el('li', {}, el('p', {}, `It ends with “vp is set up: this is machine ${name}”, and ${name} shows as paired here.`)));
  return el('div', { class: 'card wizard-step' },
    heading(`Pair ${name}`, `Pairing installs vp on ${name} and gives it its own token. It gets no keys until you grant one in the next step.`),
    el('ol', { class: 'howto' }, steps), wait,
    n.pair ? el('details', {}, el('summary', {}, 'Other ways to pair'),
      el('p', {}, `If ${name} already has vp, run `, el('code', {}, 'vp pair'), ' there and type the code.'),
      el('p', {}, 'Or run one line with the code in it. An agent can run it for you, but the code then sits in its transcript:'), cmd(added.install)) : null,
    el('div', { class: 'bar actions' }, other));
}

function machineStep(d) {
  const n = d.network;
  const local = n.kind === 'local';
  const ms = wiz.state.machines;
  if (wiz.added) return pairing(n, wiz.added, ms.find((m) => m.name === wiz.added.machine));
  const enrolled = ms.filter((m) => m.token === 'enrolled');
  const waiting = ms.filter((m) => m.token === 'pending' || m.token === 'expired');
  const peers = n.kind === 'tailnet' ? n.tailscale.peers : [];
  if (wiz.peer !== '' && !peers.some((p) => p.name === wiz.peer)) wiz.peer = peers.length ? peers[0].name : '';
  const peer = peers.find((p) => p.name === wiz.peer);
  const pick = peers.length ? [
    el('p', {}, 'Machines on your tailnet:'),
    el('div', { class: 'options', role: 'radiogroup', 'aria-label': 'Machine' },
      peers.map((p) => choice('peer', p.name, p === peer, p.name, [p.ips[0], p.os, p.online ? 'online' : 'offline', p.tagged ? 'tag:agent' : ''].filter(Boolean).join(' · '))),
      choice('peer', '', !peer, 'Another machine', 'Type its name and tailnet IP.')),
    n.tailscale.hidden ? el('p', { class: 'muted small' }, `${plural(n.tailscale.hidden, 'phone or Windows device', 'phones or Windows devices')} not shown: vp runs on Linux and macOS.`) : null,
  ] : null;
  const name = el('input', { name: 'name', spellcheck: 'false', required: true, value: peer ? peer.name : ms.some((m) => m.name === 'laptop') ? '' : local ? 'this-computer' : 'laptop' });
  const addr = el('input', { name: 'address', spellcheck: 'false', value: local ? '127.0.0.1' : '', placeholder: n.kind === 'tailnet' ? 'run tailscale ip -4 on it, such as 100.101.102.103' : 'empty: any address, by its token' });
  const form = stepForm([
    heading('Pair a machine', local ? 'Pair this computer, so programs on it reach the broker.' : 'Pick the computer your agents run on. Next you run one command on it, which installs vp there and pairs it with this broker. It gets no keys until you grant one.'),
    enrolled.length ? doneNote(`${enrolled.map((m) => m.name).join(', ')} ${enrolled.length === 1 ? 'is' : 'are'} paired.`) : null,
    waiting.map((m) => el('div', { class: 'bar' }, dot(), el('strong', {}, m.name), el('span', { class: 'grow muted small' }, m.token === 'expired' ? 'its code expired' : 'waiting to pair'),
      el('button', { type: 'button', onclick: (e) => pairAgain(m.name, e.currentTarget) }, 'Show its command'))),
    pick,
    n.kind === 'tailnet' && !peers.length && n.tailscale.error ? el('p', { class: 'muted small' }, `The broker can't list your tailnet: ${n.tailscale.error}`) : null,
    el('div', { class: 'form-row' }, el('label', { class: 'field' }, 'Name', name),
      peer ? null : el('label', { class: 'field grow' }, n.kind === 'tailnet' ? 'Its tailnet IP' : 'Address (optional)', addr)),
  ], 'Get pairing command', async (f) => {
    const address = peer ? peer.ips.join(',') : f.address.value.trim();
    wiz.added = { ...(await post('/api/setup/machine', new URLSearchParams({ name: f.name.value.trim(), address }))), until: Date.now() + 3600e3 };
    wiz.auto = false;
    return true;
  }, enrolled.length ? el('button', { type: 'button', onclick: () => { wiz.auto = true; wiz.at = ''; setupLoad().catch(report); } }, 'Skip: use ' + enrolled[0].name) : null);
  form.addEventListener('change', (e) => { if (e.target.name === 'peer') { wiz.peer = e.target.value; setupRender(); } });
  return form;
}

function requestStep() {
  const st = wiz.state;
  const enrolled = st.machines.filter((m) => m.token === 'enrolled').map((m) => m.name);
  const g = st.grants.find((x) => x.state === 'active' && x.mode === 'proxy' && enrolled.includes(x.machine));
  if (!g) {
    const guess = (s) => (st.providers.find((p) => s.toLowerCase().includes(p.name)) || st.providers.find((p) => p.name === 'anthropic') || st.providers[0] || {}).name;
    const secret = el('select', { name: 'secret', required: true, 'aria-label': 'Secret' }, st.secrets.map((s) => el('option', { value: s.name }, s.name)));
    const known = st.secrets.find((s) => st.providers.some((p) => s.name.toLowerCase().includes(p.name)));
    if (known) secret.value = known.name;
    const provider = el('select', { name: 'provider', required: true, 'aria-label': 'API' }, st.providers.map((p) => el('option', { value: p.name }, `${cap(p.name)} (${p.host})`)));
    provider.value = guess(secret.value || '');
    secret.addEventListener('change', () => { provider.value = guess(secret.value); });
    return stepForm([
      heading('First request', 'Grant the key to the machine, then make one request through vp and watch it arrive with the real key swapped in.'),
      el('div', { class: 'sentence' }, el('span', {}, 'Give'),
        el('label', {}, el('span', { class: 'sr' }, 'Machine'), el('select', { name: 'machine', required: true }, enrolled.map((m) => el('option', { value: m }, m)))),
        el('label', {}, el('span', { class: 'sr' }, 'Secret'), secret), el('span', {}, 'for'), el('label', {}, el('span', { class: 'sr' }, 'API'), provider)),
    ], 'Grant', (f) => post('/api/grant', new URLSearchParams({ machine: f.machine.value, secret: f.secret.value, provider: f.provider.value })).then(() => true));
  }
  const p = st.providers.find((x) => x.host === g.host);
  const try_ = p && TRIES[p.name] ? TRIES[p.name](g.var) : '';
  return el('div', { class: 'card wizard-step' },
    heading('First request', `${g.machine} has ${g.secret} as ${g.var}. Make one request through vp:`),
    try_ ? [el('p', {}, `On ${g.machine}:`), cmd(`vp run -- sh -c '${try_}'`)]
      : el('p', {}, `On ${g.machine}, start any program that calls ${g.host} with vp run, such as: `, el('code', {}, 'vp run -- your-agent'), `. It reads ${g.var}.`),
    el('p', { class: 'muted small' }, `The program sees only a placeholder in ${g.var}; the broker swaps the real key in on its way to ${g.host}.`),
    el('p', { class: 'bar muted' }, el('span', { class: 'spinner', 'aria-hidden': 'true' }), 'Waiting for the first swapped request…'));
}

function doneStep() {
  const st = wiz.state;
  const used = st.grants.filter((g) => g.used).sort((a, b) => b.used - a.used)[0];
  return el('div', { class: 'card wizard-step finished' },
    el('div', { class: 'bar' }, dot('ok'), el('h1', {}, 'vp is set up')),
    el('p', {}, used ? `${used.machine} just used ${used.secret} through the broker, and its program never saw the real key.` : 'Every step is done.'),
    el('p', { class: 'muted' }, 'From here, the owner page grants keys to machines, shows what they used, and revokes them. Run this setup again any time from /setup.'),
    el('div', { class: 'bar actions' }, el('span', { class: 'grow' }), el('a', { class: 'button primary', href: '/' }, 'Open the owner page')));
}

function setupRender() {
  const d = wiz.data;
  const n = d.steps.findIndex((s) => s.id === wiz.at);
  const steps = el('ol', { class: 'steps', 'aria-label': 'Setup steps' }, d.steps.map((s, i) =>
    el('li', { class: (s.done ? 'done' : '') + (s.id === wiz.at ? ' current' : ''), 'aria-current': s.id === wiz.at ? 'step' : null },
      el('button', { type: 'button', disabled: !s.done && s.id !== d.next && s.id !== wiz.at, onclick: () => { wiz.auto = false; wiz.at = s.id; wiz.added = null; setupRender(); } },
        el('span', { class: 'num' }, s.done ? '✓' : String(i + 1)), el('span', {}, STEP_NAMES[s.id])))));
  const view = { keys: keysStep, network: networkStep, machine: machineStep, request: requestStep, done: doneStep }[wiz.at](d);
  $('#app').replaceChildren(
    el('div', { class: 'wizard' },
      el('aside', {}, el('p', { class: 'muted small' }, n < 0 ? 'Set up' : `Step ${n + 1} of ${d.steps.length}`), steps),
      el('section', { class: 'wizard-body' }, [view].flat())));
  [...document.querySelectorAll('.wizard-step input')].find((i) => i.type !== 'radio' && !i.value)?.focus();
}
