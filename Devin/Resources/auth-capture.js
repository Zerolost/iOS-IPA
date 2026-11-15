(() => {
  if (window.__devinAuthHook) return;
  const origin = 'https://api.devin.ai';
  let stopped = false;
  let timer = null;
  let inFlight = null;
  let lastRead = -Infinity;
  let revision = 0;
  let lastToken = '';
  let lastOrg = '';
  const pending = new Set();
  const chain = Symbol.for('devin.bridge.hook');
  const mark = (hook, previous) => Object.defineProperty(hook, chain, {value: {previous, active: () => !stopped}});
  const restore = (target, key, hook, previous) => {
    if (target[key] !== hook) return;
    let value = previous;
    while (typeof value === 'function') {
      const node = value[chain];
      if (!node || node.active()) break;
      value = node.previous;
    }
    target[key] = value;
  };
  const clean = value => typeof value === 'string' && value.length <= 32768 && !/[\u0000-\u001f\u007f]/.test(value) ? value.trim() : '';
  const isAPI = input => {
    try {
      const value = typeof input === 'string' ? input : input instanceof URL ? input.href : input && input.url;
      return typeof value === 'string' && new URL(value, window.location.href).origin === origin;
    } catch (_) { return false; }
  };
  const report = (token, org) => {
    token = clean(token).replace(/^Bearer\s+/i, '');
    org = clean(org);
    if (stopped || !token || !org) return;
    revision++;
    if (token === lastToken && org === lastOrg) return;
    try {
      const bridge = window.webkit.messageHandlers.devinAuth;
      bridge.postMessage({token, org});
      lastToken = token;
      lastOrg = org;
    } catch (_) {}
  };
  const read = method => new Promise(resolve => {
    let done = false;
    const finish = value => {
      if (done) return;
      done = true;
      clearTimeout(timeout);
      pending.delete(finish);
      resolve(clean(value));
    };
    const timeout = setTimeout(() => finish(''), 4000);
    pending.add(finish);
    Promise.resolve().then(() => {
      if (stopped) return '';
      const debug = window.devinDebug;
      return debug && typeof debug[method] === 'function' ? Reflect.apply(debug[method], debug, []) : '';
    }).then(finish, () => finish(''));
  });
  const refresh = () => {
    if (stopped) return Promise.resolve();
    if (inFlight) return inFlight;
    if (Date.now() - lastRead < 5000) return Promise.resolve();
    lastRead = Date.now();
    const version = revision;
    inFlight = Promise.all([read('getAccessToken'), read('getOrgId')]).then(values => {
      if (!stopped && version === revision) report(values[0], values[1]);
    }).then(() => { inFlight = null; }, () => { inFlight = null; });
    return inFlight;
  };
  const headers = source => {
    const out = Object.create(null);
    if (!source) return out;
    try {
      if (typeof source.get === 'function') {
        for (const name of ['authorization', 'x-cog-org-id']) {
          const value = source.get(name);
          if (typeof value === 'string') out[name] = value;
        }
      } else if (Array.isArray(source)) {
        for (const pair of source) {
          if (!Array.isArray(pair) || typeof pair[0] !== 'string') continue;
          const name = pair[0].toLowerCase();
          if (name === 'authorization' || name === 'x-cog-org-id') out[name] = clean(pair[1]);
        }
      } else {
        for (const name of Object.keys(source)) {
          const key = name.toLowerCase();
          if (key === 'authorization' || key === 'x-cog-org-id') out[key] = clean(source[name]);
        }
      }
    } catch (_) {}
    return out;
  };
  const originalFetch = window.fetch;
  const fetchHook = function (input, init) {
    const result = Reflect.apply(originalFetch, this, arguments);
    try {
      if (!stopped && isAPI(input)) {
        const h = Object.assign(Object.create(null), headers(input && input.headers), headers(init && init.headers));
        report(h.authorization, h['x-cog-org-id']);
      }
    } catch (_) {}
    return result;
  };
  mark(fetchHook, originalFetch);
  if (typeof originalFetch === 'function') window.fetch = fetchHook;
  const proto = window.XMLHttpRequest && window.XMLHttpRequest.prototype;
  const states = new WeakMap();
  const originalOpen = proto && proto.open;
  const originalHeader = proto && proto.setRequestHeader;
  const originalSend = proto && proto.send;
  const openHook = function (method, url) {
    const result = Reflect.apply(originalOpen, this, arguments);
    try { states.set(this, {api: !stopped && isAPI(url), headers: Object.create(null)}); } catch (_) {}
    return result;
  };
  const headerHook = function (name, value) {
    const result = Reflect.apply(originalHeader, this, arguments);
    try {
      const state = states.get(this);
      if (!stopped && state && state.api && typeof name === 'string') {
        const key = name.toLowerCase();
        if (key === 'authorization' || key === 'x-cog-org-id') {
          const item = clean(value);
          state.headers[key] = key in state.headers ? state.headers[key] + ', ' + item : item;
        }
      }
    } catch (_) {}
    return result;
  };
  const sendHook = function () {
    const result = Reflect.apply(originalSend, this, arguments);
    try {
      const state = states.get(this);
      if (!stopped && state && state.api) report(state.headers.authorization, state.headers['x-cog-org-id']);
    } catch (_) {}
    return result;
  };
  mark(openHook, originalOpen);
  mark(headerHook, originalHeader);
  mark(sendHook, originalSend);
  if (proto && originalOpen && originalHeader && originalSend) {
    proto.open = openHook;
    proto.setRequestHeader = headerHook;
    proto.send = sendHook;
  }
  const dispose = () => {
    if (stopped) return;
    stopped = true;
    clearTimeout(timer);
    for (const finish of Array.from(pending)) finish('');
    window.removeEventListener('pagehide', dispose);
    window.removeEventListener('unload', dispose);
    restore(window, 'fetch', fetchHook, originalFetch);
    if (proto) {
      restore(proto, 'open', openHook, originalOpen);
      restore(proto, 'setRequestHeader', headerHook, originalHeader);
      restore(proto, 'send', sendHook, originalSend);
    }
    if (window.__devinAuthHook === control) delete window.__devinAuthHook;
    lastToken = '';
    lastOrg = '';
  };
  const tick = () => {
    if (stopped) return;
    refresh();
    timer = setTimeout(tick, 30000);
  };
  const control = {refresh, dispose};
  window.__devinAuthHook = control;
  window.addEventListener('pagehide', dispose);
  window.addEventListener('unload', dispose);
  tick();
})();
