const out = {url: '', token: '', org: '', reqs: [], ls: [], issues: []};
const issue = value => { if (!out.issues.includes(value)) out.issues.push(value); };
const safeURL = (value, apiOnly) => {
  if (typeof value !== 'string') return '';
  try {
    const u = new URL(value, window.location.href);
    if (apiOnly && u.origin !== 'https://api.devin.ai') return '';
    if (!['http:', 'https:'].includes(u.protocol)) return '';
    const path = u.pathname.replace(/[\u0000-\u001f\u007f]/g, '').slice(0, 512);
    return apiOnly ? path : u.origin + path;
  } catch (_) { return ''; }
};
try { out.url = safeURL(window.location.href, false); } catch (_) { issue('url:unavailable'); }
try {
  const storage = window.localStorage;
  for (let i = 0; i < Math.min(storage.length, 80); i++) {
    const key = storage.key(i);
    if (typeof key === 'string') out.ls.push(key.slice(0, 160));
  }
} catch (_) { issue('ls:unavailable'); }
try {
  out.reqs = window.performance.getEntriesByType('resource')
    .map(entry => safeURL(entry.name, true)).filter(Boolean).slice(-12);
} catch (_) { issue('reqs:unavailable'); }
const read = (method, field) => new Promise(resolve => {
  let done = false;
  const finish = (value, reason) => {
    if (done) return;
    done = true;
    clearTimeout(timer);
    if (reason) issue(field + ':' + reason);
    if (typeof value !== 'string') {
      if (!reason) issue(field + ':not-string');
      resolve('');
    } else if (value.length > 32768 || /[\u0000-\u001f\u007f]/.test(value)) {
      issue(field + ':invalid-string');
      resolve('');
    } else { resolve(value.trim()); }
  };
  const timer = setTimeout(() => finish('', 'timeout'), 4000);
  Promise.resolve().then(() => {
    const debug = window.devinDebug;
    if (!debug || typeof debug[method] !== 'function') {
      finish('', 'unavailable');
      return '';
    }
    return Reflect.apply(debug[method], debug, []);
  }).then(value => finish(value), () => finish('', 'rejected'));
});
[out.token, out.org] = await Promise.all([read('getAccessToken', 'token'), read('getOrgId', 'org')]);
return out;
