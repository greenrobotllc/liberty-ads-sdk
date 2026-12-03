// Liberty rewarded ads for web, Capacitor (iOS, Mac Catalyst, Android) and WebView2 games.
// Protocol: ../docs/PROTOCOL.md. No dependencies; one ES module.
//
//   import { RewardedAd } from '@greenrobot/liberty-ads';
//   const ad = new RewardedAd({ serverURL: 'https://ads.example.com', unitID: 'rz_abc123' });
//   await ad.load();                       // throws { code: 'no_fill' } when there is none
//   const result = await ad.show();        // call from a click handler so sound may play
//   if (result.rewarded) coins += result.reward.amount;

export const SDK_VERSION = '1.0.0';
const DEVICE_KEY = 'com.greenrobot.libertyads.device-id';

export class RewardedAdError extends Error {
  constructor(code, message) {
    super(message || code);
    this.code = code; // no_fill | unknown_unit | rate_limited | not_ready | expired | invalid_response | network
  }
}

/** https, or http on a local development host. */
export function isAllowedURL(value) {
  let url;
  try { url = new URL(value); } catch { return false; }
  if (url.protocol === 'https:') return true;
  if (url.protocol !== 'http:') return false;
  const h = url.hostname;
  return h === 'localhost' || h === '127.0.0.1' || h === '[::1]' || h.endsWith('.localhost') || h.endsWith('.test');
}

export function detectPlatform(win = globalThis) {
  const cap = win.Capacitor?.getPlatform?.();
  const ua = win.navigator?.userAgent || '';
  if (cap === 'ios') return /Macintosh/.test(ua) ? 'catalyst' : (/iPad/.test(ua) ? 'ipados' : 'ios');
  if (cap === 'android') return 'android';
  if (win.chrome?.webview) return 'windows'; // WebView2 host
  return 'web';
}

function deviceID(storage) {
  try {
    const existing = storage?.getItem(DEVICE_KEY);
    if (existing && /^[0-9a-f-]{36}$/.test(existing)) return existing;
    const id = crypto.randomUUID();
    storage?.setItem(DEVICE_KEY, id);
    return id;
  } catch {
    return crypto.randomUUID(); // storage blocked: a per-session id
  }
}

export class RewardedAd {
  /**
   * @param {object} o
   * @param {string} o.serverURL  adserver or Liberty network base URL
   * @param {string} o.unitID     rz_… (adserver zone) or ru_… (network unit)
   * @param {string} [o.userID]   your player id, echoed to the server-side callback
   * @param {string} [o.customData]
   * @param {(url: string) => void} [o.openURL] how to open the advertiser's page (default: new window)
   * @param {Storage} [o.storage] where the random install id lives (default: localStorage)
   * @param {typeof fetch} [o.fetch]
   */
  constructor(o) {
    if (!o?.serverURL || !o?.unitID) throw new TypeError('serverURL and unitID are required');
    if (!isAllowedURL(o.serverURL)) throw new TypeError('serverURL must be https');
    this.serverURL = o.serverURL.replace(/\/+$/, '');
    this.unitID = o.unitID;
    this.userID = o.userID;
    this.customData = o.customData;
    this.openURL = o.openURL || ((url) => globalThis.open?.(url, '_blank', 'noopener'));
    this._fetch = o.fetch || globalThis.fetch.bind(globalThis);
    this._storage = o.storage ?? globalThis.localStorage;
    this.ad = null;
    this.state = 'idle';
  }

  get deviceID() { return deviceID(this._storage); }
  get isReady() { return this.state === 'ready' && !!this.ad && new Date(this.ad.expires_at) > new Date(); }

  async load() {
    if (this.state === 'loading' || this.state === 'showing') return;
    this.state = 'loading';
    try {
      const q = new URLSearchParams({
        device_id: this.deviceID,
        platform: detectPlatform(),
        sdk_version: SDK_VERSION,
      });
      if (this.userID) q.set('user_id', String(this.userID).slice(0, 128));
      if (this.customData) q.set('custom_data', String(this.customData).slice(0, 1024));
      const url = `${this.serverURL}/api/v1/rewarded/${encodeURIComponent(this.unitID)}/ad?${q}`;
      const res = await this._request(url, { headers: { Accept: 'application/json' } });
      if (res.status === 204) throw new RewardedAdError('no_fill');
      if (res.status === 404) throw new RewardedAdError('unknown_unit');
      if (res.status === 429) throw new RewardedAdError('rate_limited');
      if (!res.ok) throw new RewardedAdError('invalid_response', `HTTP ${res.status}`);
      const body = await res.json();
      if (body.source !== 'server' || !body.ad) throw new RewardedAdError('no_fill');
      this.ad = validate(body.ad);
      if (globalThis.document) await preload(this.ad);
      this.state = 'ready';
    } catch (e) {
      this.state = 'idle';
      throw e;
    }
  }

  /**
   * Shows the ad over the page. Resolves when the player closes it:
   * `{ rewarded: true, reward: { type, amount, transactionID, receipt } }` or
   * `{ rewarded: false, reason: 'dismissed' | <server reason> }`.
   */
  async show({ container = globalThis.document?.body } = {}) {
    if (this.state !== 'ready' || !this.ad) throw new RewardedAdError('not_ready');
    if (!this.isReady) { this.state = 'idle'; throw new RewardedAdError('expired'); }
    this.state = 'showing';
    try {
      return await new Viewing(this, container).run();
    } finally {
      this.state = 'finished';
    }
  }

  async _start() {
    const res = await this._post(this.ad.start_url, { device_id: this.deviceID });
    if (!res.ok) throw new RewardedAdError('invalid_response', `start HTTP ${res.status}`);
  }

  async _complete(watchedSeconds) {
    const res = await this._post(this.ad.complete_url, {
      device_id: this.deviceID,
      watched_seconds: Math.round(watchedSeconds * 10) / 10,
    });
    let body = {};
    try { body = await res.json(); } catch { /* empty body */ }
    if (res.ok && body.rewarded) {
      return {
        rewarded: true,
        reward: {
          type: body.reward?.type ?? this.ad.reward.type,
          amount: body.reward?.amount ?? this.ad.reward.amount,
          transactionID: body.transaction_id,
          receipt: body.receipt,
        },
      };
    }
    if (res.status === 409 || res.status === 422 || body.rewarded === false) {
      return { rewarded: false, reason: body.reason || `HTTP ${res.status}` };
    }
    throw new RewardedAdError('invalid_response', `complete HTTP ${res.status}`);
  }

  _post(url, body) {
    return this._request(url, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
      body: JSON.stringify(body),
    });
  }

  async _request(url, init) {
    try {
      return await this._fetch(url, { ...init, credentials: 'omit', cache: 'no-store' });
    } catch (e) {
      throw new RewardedAdError('network', e?.message);
    }
  }
}

function validate(ad) {
  for (const k of ['media_url', 'click_url', 'start_url', 'complete_url']) {
    if (!isAllowedURL(ad[k])) throw new RewardedAdError('invalid_response', `insecure ${k}`);
  }
  if (ad.icon_url && !isAllowedURL(ad.icon_url)) ad.icon_url = null;
  if (!['video', 'image'].includes(ad.format)) throw new RewardedAdError('invalid_response', 'format');
  ad.duration_seconds = Math.max(1, Number(ad.duration_seconds) || 0);
  ad.min_view_seconds = Math.min(Math.max(0, Number(ad.min_view_seconds) || 0), ad.duration_seconds);
  return ad;
}

function preload(ad) {
  return new Promise((resolve) => {
    const done = () => resolve();
    setTimeout(done, 8000); // show anyway; the browser keeps buffering
    if (ad.format === 'image') {
      const img = new Image();
      img.onload = img.onerror = done;
      img.src = ad.media_url;
    } else {
      const v = document.createElement('video');
      v.preload = 'auto';
      v.muted = true;
      v.oncanplaythrough = v.onerror = done;
      v.src = ad.media_url;
      v.load();
    }
  });
}

const STYLE = `
:host{all:initial;position:fixed;inset:0;z-index:2147483647;font:15px/1.35 -apple-system,system-ui,sans-serif;color:#fff}
.root{position:absolute;inset:0;background:#000;display:flex;align-items:center;justify-content:center}
video,img.media{max-width:100%;max-height:100%;width:100%;height:100%;object-fit:contain}
.top{position:absolute;top:16px;left:16px;right:16px;display:flex;gap:8px;align-items:center;z-index:2}
.badge{background:#ffd60a;color:#000;font-weight:700;font-size:12px;padding:2px 6px;border-radius:4px}
.pill{background:rgba(0,0,0,.6);padding:5px 10px;border-radius:999px;font-weight:600;font-variant-numeric:tabular-nums}
.sp{flex:1}
button{font:inherit;cursor:pointer;border:0}
.round{width:32px;height:32px;border-radius:50%;background:rgba(0,0,0,.6);color:#fff;font-size:16px;font-weight:700}
.bottom{position:absolute;left:16px;right:16px;bottom:16px;display:flex;gap:12px;align-items:center;background:rgba(0,0,0,.6);padding:12px;border-radius:12px}
.icon{width:44px;height:44px;border-radius:10px;object-fit:cover}
.text{flex:1;min-width:0}.h{font-weight:700}.b{opacity:.85;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.cta{background:#0a84ff;color:#fff;padding:8px 16px;border-radius:8px;font-weight:600}
.end{position:absolute;inset:0;background:rgba(0,0,0,.85);display:none;flex-direction:column;gap:14px;align-items:center;justify-content:center;text-align:center;padding:32px}
.end.on{display:flex}.end .icon{width:96px;height:96px;border-radius:22px}.end .h{font-size:28px}
.links{display:flex;gap:16px}.link{background:none;color:#fff;text-decoration:underline}
.confirm{position:absolute;inset:0;background:rgba(0,0,0,.7);display:none;align-items:center;justify-content:center}
.confirm.on{display:flex}.dlg{background:#1c1c1e;padding:20px;border-radius:14px;max-width:320px;text-align:center}
.dlg .row{display:flex;gap:10px;justify-content:center;margin-top:14px}
.ghost{background:#3a3a3c;color:#fff;padding:8px 14px;border-radius:8px}
.danger{background:#ff453a;color:#fff;padding:8px 14px;border-radius:8px}
`;

class Viewing {
  constructor(owner, container) {
    this.owner = owner;
    this.ad = owner.ad;
    this.container = container;
    this.watched = 0;
    this.reward = 'pending'; // pending | granting | granted | refused
    this.result = null;
    this.ended = false;
    this.confirming = false;
    this.started = null;
  }

  run() {
    return new Promise((resolve) => {
      this.resolve = resolve;
      this.build();
      this.started = this.sendStart();
      this.media.play?.().catch(() => { this.media.muted = true; this.media.play().catch(() => {}); });
      let last = performance.now();
      this.timer = setInterval(() => {
        const now = performance.now();
        const dt = (now - last) / 1000;
        last = now;
        this.tick(dt);
      }, 200);
      this.onVisibility = () => { if (document.hidden) this.media.pause?.(); else if (!this.confirming && !this.ended) this.media.play?.().catch(() => {}); };
      document.addEventListener('visibilitychange', this.onVisibility);
      this.onKey = (e) => { if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); this.requestClose(); } };
      window.addEventListener('keydown', this.onKey, true);
    });
  }

  tick(dt) {
    if (document.hidden || this.ended || this.confirming || dt > 2) return;
    const playing = this.ad.format === 'image' || (!this.media.paused && this.media.readyState >= 3);
    if (!playing) return;
    this.watched += dt;
    if (this.ad.format === 'image' && this.watched >= this.ad.duration_seconds) this.showEnd();
    if (this.reward === 'pending' && this.watched >= this.ad.min_view_seconds) this.grant();
    this.render();
  }

  async sendStart() {
    for (let i = 0; i < 3; i++) {
      try { await this.owner._start(); return true; } catch { await sleep(1000 * (i + 1)); }
    }
    return false;
  }

  async grant() {
    this.reward = 'granting';
    this.render();
    await this.started;
    for (let i = 0; i < 3; i++) {
      try {
        this.result = await this.owner._complete(this.watched);
        this.reward = this.result.rewarded ? 'granted' : 'refused';
        break;
      } catch (e) {
        if (i === 2) { this.result = { rewarded: false, reason: `network: ${e.message}` }; this.reward = 'refused'; }
        else await sleep(1000 * (i + 1));
      }
    }
    this.render();
    if (this.closeWhenGranted) this.finish();
  }

  requestClose() {
    if (this.reward === 'pending') {
      this.media.pause?.();
      this.confirming = true;
      this.render();
    } else if (this.reward === 'granting') {
      this.closeWhenGranted = true;
    } else {
      this.finish();
    }
  }

  showEnd() {
    this.ended = true;
    if (this.reward === 'pending' && this.watched + 1 >= this.ad.min_view_seconds) this.grant();
    this.render();
  }

  finish() {
    if (!this.resolve) return;
    clearInterval(this.timer);
    document.removeEventListener('visibilitychange', this.onVisibility);
    window.removeEventListener('keydown', this.onKey, true);
    this.media.pause?.();
    this.host.remove();
    const resolve = this.resolve;
    this.resolve = null;
    resolve(this.result || { rewarded: false, reason: 'dismissed' });
  }

  click() {
    this.media.pause?.();
    this.owner.openURL(this.ad.click_url);
  }

  build() {
    const ad = this.ad;
    this.host = document.createElement('div');
    this.host.setAttribute('role', 'dialog');
    this.host.setAttribute('aria-label', 'Advertisement');
    const root = this.host.attachShadow({ mode: 'closed' });
    const el = (tag, cls, text) => {
      const n = document.createElement(tag);
      if (cls) n.className = cls;
      if (text != null) n.textContent = text; // never innerHTML: ad text is untrusted
      return n;
    };
    const style = el('style'); style.textContent = STYLE;
    const wrap = el('div', 'root');

    if (ad.format === 'video') {
      this.media = el('video', 'media');
      this.media.playsInline = true;
      this.media.setAttribute('playsinline', '');
      this.media.preload = 'auto';
      this.media.src = ad.media_url;
      this.media.addEventListener('ended', () => this.showEnd());
    } else {
      this.media = el('img', 'media');
      this.media.alt = ad.headline || 'Advertisement';
      this.media.src = ad.media_url;
    }
    wrap.append(this.media);

    const top = el('div', 'top');
    this.pill = el('span', 'pill');
    const mute = el('button', 'round', '🔊');
    mute.setAttribute('aria-label', 'Mute');
    mute.onclick = () => { this.media.muted = !this.media.muted; mute.textContent = this.media.muted ? '🔇' : '🔊'; };
    const close = el('button', 'round', '✕');
    close.setAttribute('aria-label', 'Close ad');
    close.onclick = () => this.requestClose();
    top.append(el('span', 'badge', 'Ad'), this.pill, el('span', 'sp'));
    if (ad.format === 'video') top.append(mute);
    top.append(close);

    const icon = () => { const i = el('img', 'icon'); i.alt = ''; i.src = ad.icon_url; return i; };
    const cta = () => { const b = el('button', 'cta', ad.cta || 'Learn more'); b.onclick = () => this.click(); return b; };
    this.bottom = el('div', 'bottom');
    const text = el('div', 'text');
    if (ad.headline) text.append(el('div', 'h', ad.headline));
    if (ad.body) text.append(el('div', 'b', ad.body));
    if (ad.icon_url) this.bottom.append(icon());
    this.bottom.append(text, cta());

    this.end = el('div', 'end');
    if (ad.icon_url) this.end.append(icon());
    if (ad.headline) this.end.append(el('div', 'h', ad.headline));
    if (ad.body) this.end.append(el('div', '', ad.body));
    this.end.append(cta());
    const links = el('div', 'links');
    if (ad.format === 'video') {
      const replay = el('button', 'link', 'Replay');
      replay.onclick = () => { this.ended = false; this.media.currentTime = 0; this.media.play(); this.render(); };
      links.append(replay);
    }
    this.closeLink = el('button', 'link', 'Close');
    this.closeLink.onclick = () => this.requestClose();
    links.append(this.closeLink);
    this.end.append(links);

    this.confirm = el('div', 'confirm');
    const dlg = el('div', 'dlg');
    const keep = el('button', 'ghost', 'Keep watching');
    keep.onclick = () => { this.confirming = false; this.media.play?.().catch(() => {}); this.render(); };
    const leave = el('button', 'danger', 'Close');
    leave.onclick = () => this.finish();
    const row = el('div', 'row'); row.append(keep, leave);
    dlg.append(el('div', 'h', 'Close this ad?'), el('div', '', "You won't get the reward if you close it now."), row);
    this.confirm.append(dlg);

    wrap.append(top, this.bottom, this.end, this.confirm);
    root.append(style, wrap);
    this.container.append(this.host);
    this.render();
  }

  render() {
    const left = Math.max(0, Math.ceil(this.ad.min_view_seconds - this.watched));
    const r = this.result?.reward;
    this.pill.textContent = {
      pending: `🎁 Reward in ${left}s`,
      granting: 'Granting reward…',
      granted: `✓ Reward earned: ${r?.amount} ${r?.type}`,
      refused: 'No reward this time',
    }[this.reward];
    this.end.classList.toggle('on', this.ended);
    this.bottom.style.display = this.ended ? 'none' : '';
    this.confirm.classList.toggle('on', this.confirming);
    this.closeLink.textContent = this.reward === 'granted' ? 'Collect reward' : 'Close';
  }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
