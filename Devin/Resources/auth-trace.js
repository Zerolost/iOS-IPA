(() => {
  if (window.__devinTraceHook) return;
  let stopped = false;
  const listeners = new Set();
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
  const pathFor = input => {
    try {
      const value = typeof input === 'string' ? input : input instanceof URL ? input.href : input && input.url;
      if (typeof value !== 'string') return '';
      const u = new URL(value, window.location.href);
      if (u.origin !== 'https://api.devin.ai') return '';
      return u.pathname.replace(/[\u0000-\u001f\u007f]/g, '').slice(0, 512);
    } catch (_) { return ''; }
  };
  const allowed = name => /^x-cog-[a-z0-9-]+$/.test(name) && !/(auth|token|cookie|secret|credential|session|key)/.test(name) || name === 'content-type';
  const safeValue = value => typeof value === 'string' && value.length <= 512 && !/[\u0000-\u001f\u007f]/.test(value) && !/bearer\s|eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\./i.test(value);
  const headers = source => {
    const out = Object.create(null);
    const add = (value, name) => {
      if (typeof name !== 'string') return;
      const key = name.toLowerCase();
      if (allowed(key) && safeValue(value)) out[key] = value;
    };
    try {
      if (!source) return out;
      if (Array.isArray(source)) {
        for (const pair of source) if (Array.isArray(pair)) add(pair[1], pair[0]);
      } else if (typeof source.forEach === 'function') {
        source.forEach(add);
      } else {
        for (const name of Object.keys(source)) if (allowed(name.toLowerCase())) add(source[name], name);
      }
    } catch (_) {}
    return out;
  };
  const infoFor = (input, init) => {
    const url = pathFor(input);
    if (!url) return null;
    const candidate = init && init.method || input && input.method || 'GET';
    const method = typeof candidate === 'string' && /^[a-z]{1,16}$/i.test(candidate) ? candidate.toUpperCase() : 'GET';
    return {url, method, headers: Object.assign({}, headers(input && input.headers), headers(init && init.headers))};
  };
  const post = (req, status) => {
    if (stopped || !req) return;
    try {
      window.webkit.messageHandlers.devinTrace.postMessage({req, status: typeof status === 'number' && Number.isFinite(status) && status >= 0 && status <= 599 ? status : 0});
    } catch (_) {}
  };
  const originalFetch = window.fetch;
  const fetchHook = function (input, init) {
    let req = null;
    try { if (!stopped) req = infoFor(input, init); } catch (_) {}
    const result = Reflect.apply(originalFetch, this, arguments);
    if (req) {
      try {
        Promise.prototype.then.call(result, response => {
          try { post(req, response.status); } catch (_) {}
        }, () => post(req, 0));
      } catch (_) {}
    }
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
    try {
      const previous = states.get(this);
      if (previous && previous.detach) previous.detach();
      const req = stopped ? null : infoFor(url, {method});
      states.set(this, {req, detach: null});
    } catch (_) {}
    return result;
  };
  const headerHook = function (name, value) {
    const result = Reflect.apply(originalHeader, this, arguments);
    try {
      const state = states.get(this);
      if (state && state.req && typeof name === 'string') {
        const key = name.toLowerCase();
        if (allowed(key) && safeValue(value)) {
          const previous = state.req.headers[key];
          const combined = previous ? previous + ', ' + value : value;
          if (safeValue(combined)) state.req.headers[key] = combined;
        }
      }
    } catch (_) {}
    return result;
  };
  const sendHook = function () {
    let detach = null;
    try {
      const state = states.get(this);
      if (!stopped && state && state.req) {
        if (state.detach) state.detach();
        const xhr = this;
        const onEnd = () => {
          detach();
          try { post(state.req, xhr.status); } catch (_) {}
        };
        detach = () => {
          xhr.removeEventListener('loadend', onEnd);
          listeners.delete(detach);
          if (state.detach === detach) state.detach = null;
        };
        xhr.addEventListener('loadend', onEnd);
        state.detach = detach;
        listeners.add(detach);
      }
    } catch (_) {}
    try { return Reflect.apply(originalSend, this, arguments); }
    catch (error) { if (detach) detach(); throw error; }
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
    for (const detach of Array.from(listeners)) detach();
    window.removeEventListener('pagehide', dispose);
    window.removeEventListener('unload', dispose);
    restore(window, 'fetch', fetchHook, originalFetch);
    if (proto) {
      restore(proto, 'open', openHook, originalOpen);
      restore(proto, 'setRequestHeader', headerHook, originalHeader);
      restore(proto, 'send', sendHook, originalSend);
    }
    if (window.__devinTraceHook === control) delete window.__devinTraceHook;
  };
  const control = {dispose};
  window.__devinTraceHook = control;
  window.addEventListener('pagehide', dispose);
  window.addEventListener('unload', dispose);
})();
