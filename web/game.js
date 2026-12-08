'use strict';
// Vinyl Crate client. All game outcomes come from Postgres RPCs; this file only renders and sends intents.
// User-supplied text (display names) is only ever inserted with textContent, never innerHTML.

const $ = (id) => document.getElementById(id);
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };

// ---------- session ----------
const S = { token: null, refresh: null, uid: null, name: null, room: null, es: null, lastSeq: 0,
            catalog: new Map(), players: [], anim: [], lastTick: 0 };
const store = {
  get() { try { return JSON.parse(localStorage.getItem('vc_session') || 'null'); } catch { return null; } },
  set(v) { try { v ? localStorage.setItem('vc_session', JSON.stringify(v)) : localStorage.removeItem('vc_session'); } catch {} },
};

async function raw(path, opts = {}) {
  const headers = { 'Content-Type': 'application/json', ...(opts.headers || {}) };
  if (S.token) headers.Authorization = 'Bearer ' + S.token;
  return fetch(path, { ...opts, headers });
}
async function api(path, opts = {}) {
  let res = await raw(path, opts);
  if (res.status === 401 && S.refresh && await refreshSession()) res = await raw(path, opts);
  const text = await res.text();
  let body = null; try { body = text ? JSON.parse(text) : null; } catch { body = text; }
  if (!res.ok) {
    const msg = (body && (body.message || body.error || body.msg || body.error_description)) || ('HTTP ' + res.status);
    throw new Error(msg);
  }
  return body;
}
const rpc = (fn, args) => api('/rest/rpc/' + fn, { method: 'POST', body: JSON.stringify(args) });
const get = (path) => api('/rest/' + path);

function setSession(r) {
  S.token = r.access_token; S.refresh = r.refresh_token; S.uid = r.user.id;
  S.name = (r.user.user_metadata && r.user.user_metadata.display_name) || (r.user.email || '').split('@')[0];
  store.set({ token: S.token, refresh: S.refresh, uid: S.uid, name: S.name });
}
async function refreshSession() {
  try {
    const res = await fetch('/auth/token?grant_type=refresh_token', { method: 'POST',
      headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ refresh_token: S.refresh }) });
    if (!res.ok) return false;
    setSession(await res.json()); return true;
  } catch { return false; }
}

// ---------- views ----------
function show(view) {
  for (const v of ['auth', 'lobby', 'room']) $('view-' + v).classList.toggle('hidden', v !== view);
}
async function authCall(path, body) {
  $('auth-msg').textContent = '';
  try {
    const r = await api(path, { method: 'POST', body: JSON.stringify(body) });
    if (!r.access_token) throw new Error('Check your email to confirm, then log in.');
    setSession(r); enterLobby();
  } catch (e) { $('auth-msg').textContent = e.message; }
}
$('btn-login').onclick = () => authCall('/auth/token?grant_type=password',
  { email: $('email').value.trim(), password: $('password').value });
$('btn-signup').onclick = () => authCall('/auth/signup',
  { email: $('email').value.trim(), password: $('password').value, data: { display_name: $('display').value.trim() } });
$('btn-logout').onclick = () => { leaveRoom(); S.token = S.refresh = null; store.set(null); show('auth'); };

function enterLobby() { $('me-name').textContent = S.name; $('lobby-msg').textContent = ''; show('lobby'); }

$('btn-create').onclick = async () => {
  try {
    const r = await api('/api/rooms', { method: 'POST', body: JSON.stringify({
      max_players: +$('new-players').value, max_rounds: +$('new-rounds').value }) });
    await rpc('join_room', { p_code: r.code });
    openRoom(r.id, r.code);
  } catch (e) { $('lobby-msg').textContent = e.message; }
};
$('btn-join').onclick = async () => {
  const code = $('join-code').value.trim().toUpperCase();
  try {
    const id = await rpc('join_room', { p_code: code });
    openRoom(id, code);
  } catch (e) { $('lobby-msg').textContent = e.message; }
};
$('btn-leave').onclick = () => { leaveRoom(); enterLobby(); };

// ---------- room ----------
async function loadCatalog() {
  if (S.catalog.size) return;
  const rows = await get('pressings?select=id,variant,rarity,records(title,artist,cover_key,genre)');
  for (const p of rows) S.catalog.set(p.id, p);
}
function leaveRoom() {
  if (S.es) { S.es.close(); S.es = null; }
  S.room = null; S.lastSeq = 0; $('log').replaceChildren();
}
async function openRoom(id, code) {
  await loadCatalog();
  leaveRoom();
  S.room = { id, code, status: 'lobby' };
  $('room-code').textContent = code; $('final').classList.add('hidden');
  show('room');
  await refresh();
  connectEvents();
}
function connectEvents() {
  if (!S.room) return;
  const es = new EventSource(`/api/rooms/${S.room.id}/events?after=${S.lastSeq}&token=${encodeURIComponent(S.token)}`);
  S.es = es;
  es.addEventListener('action', (ev) => {
    const a = JSON.parse(ev.data);
    if (a.seq <= S.lastSeq) return;
    S.lastSeq = a.seq; logAction(a); queueAnim(a); refresh();
  });
  es.onerror = async () => {   // token may have expired; refresh then reconnect
    es.close();
    if (!S.room) return;
    await refreshSession();
    setTimeout(connectEvents, 2000);
  };
}

function nameOf(pid) { const p = S.players.find((x) => x.player_id === pid); return p ? p.players.display_name : 'someone'; }
function logAction(a) {
  let t;
  switch (a.type) {
    case 'join': t = `${nameOf(a.player_id)} joined`; break;
    case 'start': t = 'game started'; break;
    case 'buy': { const p = S.catalog.get(a.payload.pressing_id);
      t = `${nameOf(a.player_id)} bought ${p ? p.records.title + ' (' + p.variant + ')' : 'a record'}`; break; }
    case 'pass': t = `${nameOf(a.player_id)} passed`; break;
    case 'timeout': t = 'turn timed out'; break;
    case 'goal_claimed': t = `${nameOf(a.player_id)} completed a goal!`; break;
    case 'game_over': t = 'GAME OVER'; break;
    default: t = a.type;
  }
  const li = el('li', null, t);
  $('log').prepend(li);
}

async function refresh() {
  if (!S.room) return;
  const id = S.room.id;
  const [room, players, shop, wallet, inv, goals, prog] = await Promise.all([
    get(`rooms?id=eq.${id}&select=*`),
    get(`room_players?room_id=eq.${id}&select=seat,player_id,players(display_name)&order=seat`),
    get(`crate_slots?room_id=eq.${id}&select=slot,condition,price,pressing_id&order=slot`),
    get(`player_wallets?room_id=eq.${id}&select=cash`),
    get(`inventory?room_id=eq.${id}&select=id,condition,pressing_id&order=acquired_turn`),
    get(`room_goals?room_id=eq.${id}&select=goal_id,claimed_by,goals(name,bonus)`),
    rpc('goal_progress', { p_room: id }),
  ]);
  if (!S.room || S.room.id !== id || !room[0]) return;
  S.room = { ...S.room, ...room[0] }; S.players = players;
  renderRoom({ players, shop, wallet: wallet[0], inv, goals, prog });
  maybeTick();
}

function renderRoom({ players, shop, wallet, inv, goals, prog }) {
  const r = S.room, me = players.find((p) => p.player_id === S.uid);
  const active = r.status === 'active', myTurn = active && me && me.seat === r.current_seat;
  const cur = players.find((p) => p.seat === r.current_seat);

  $('cash').textContent = wallet ? wallet.cash : '-';
  $('turn-info').textContent = r.status === 'lobby' ? `waiting (${players.length}/${r.max_players})`
    : r.status === 'finished' ? 'finished'
    : `turn ${r.turn_no + 1}/${r.max_rounds * players.length}: ${cur ? cur.players.display_name : '?'}${myTurn ? ' (YOU)' : ''}`;

  $('btn-start').classList.toggle('hidden', !(r.status === 'lobby' && r.host_id === S.uid));
  $('btn-start').disabled = players.length < 2;
  $('btn-pass').disabled = !myTurn;

  const pl = $('players'); pl.replaceChildren();
  for (const p of players) {
    const owned = ''; // record counts are private by design
    pl.append(el('li', active && p.seat === r.current_seat ? 'turn' : '', `${p.seat + 1}. ${p.players.display_name}${p.player_id === r.host_id ? ' (host)' : ''}${owned}`));
  }

  const gl = $('goals'); gl.replaceChildren();
  for (const g of goals) {
    const line = el('li', null, `${g.goals.name} (+${g.goals.bonus})${g.claimed_by ? ' - claimed by ' + nameOf(g.claimed_by) : ''}`);
    gl.append(line);
    for (const p of prog.filter((x) => x.goal_id === g.goal_id)) {
      gl.append(el('li', 'sub', `   ${nameOf(p.player_id)}: ${p.have}/${p.need}`));
    }
  }

  const iv = $('inventory'); iv.replaceChildren();
  for (const i of inv) {
    const p = S.catalog.get(i.pressing_id); if (!p) continue;
    iv.append(el('li', p.rarity, `${p.records.title} - ${p.variant} [${COND_LABEL[i.condition]}]`));
  }

  const sh = $('shop'); sh.replaceChildren();
  S.shopRows = shop;
  for (const s of shop) {
    const p = S.catalog.get(s.pressing_id); if (!p) continue;
    const card = el('div', 'slot');
    const cv = document.createElement('canvas'); cv.width = 32; cv.height = 32;
    drawSleeve(cv.getContext('2d'), p, s.condition);
    card.append(cv, el('div', 't', p.records.title), el('div', 'a', p.records.artist),
      el('div', p.rarity, `${p.variant} / ${COND_LABEL[s.condition]}`), el('div', 'p', `${s.price} coins`));
    const b = el('button', null, 'BUY');
    b.disabled = !myTurn || !wallet || wallet.cash < s.price;
    b.onclick = () => act(() => rpc('buy_record', { p_room: S.room.id, p_slot: s.slot }));
    card.append(b); sh.append(card);
  }

  if (r.status === 'finished') showFinal();
}

async function act(fn) {
  $('room-msg').textContent = '';
  try { await fn(); } catch (e) { $('room-msg').textContent = e.message; }
  refresh();
}
$('btn-start').onclick = () => act(() => rpc('start_room', { p_room: S.room.id }));
$('btn-pass').onclick = () => act(() => rpc('pass_turn', { p_room: S.room.id }));

async function showFinal() {
  const rows = await rpc('final_standings', { p_room: S.room.id });
  const box = $('final'); box.classList.remove('hidden'); box.replaceChildren(el('h2', null, 'FINAL STANDINGS'));
  const t = el('table'); t.append(...['#', 'player', 'cash', 'collection', 'net worth'].map((h) => el('th', null, h)));
  rows.forEach((r, i) => { const tr = el('tr'); [i + 1, r.display_name, r.cash, r.collection_value, r.net_worth].forEach((v) => tr.append(el('td', null, String(v)))); t.append(tr); });
  box.append(t);
}

// Any member's client skips an expired turn; the RPC is a no-op if the deadline has not passed.
function maybeTick() {
  const r = S.room;
  if (!r || r.status !== 'active' || !r.turn_deadline) return;
  if (Date.now() > new Date(r.turn_deadline).getTime() + 500 && Date.now() - S.lastTick > 5000) {
    S.lastTick = Date.now(); rpc('tick_room', { p_room: r.id }).catch(() => {}).then(refresh);
  }
}
setInterval(() => { if (S.room) { maybeTick(); updateTimer(); } }, 1000);
function updateTimer() {
  const r = S.room; if (!r || r.status !== 'active' || !r.turn_deadline) return;
  const s = Math.max(0, Math.round((new Date(r.turn_deadline) - Date.now()) / 1000));
  const base = $('turn-info').textContent.replace(/ \[\d+s\]$/, '');
  $('turn-info').textContent = `${base} [${s}s]`;
}

// ---------- pixel art ----------
const hash = (str) => { let h = 2166136261; for (let i = 0; i < str.length; i++) { h ^= str.charCodeAt(i); h = Math.imul(h, 16777619); } return h >>> 0; };
const px = (ctx, x, y, w, h, c) => { ctx.fillStyle = PALETTE[c]; ctx.fillRect(x, y, w, h); };

// Fallback sleeve generated from the title. Replaced by web/covers/<cover_key>.png when that file exists.
function drawSleeve(ctx, p, cond) {
  const rec = p.records, h = hash(rec.title + rec.artist);
  const ramp = (h % 6) * 4, a = ramp + 1, b = ramp + 2, c = ramp + 3;
  ctx.imageSmoothingEnabled = false;
  px(ctx, 0, 0, 32, 32, (h >> 3) % 2 ? 0 : 1);
  for (let y = 0; y < 8; y++) for (let x = 0; x < 8; x++) {
    const v = hash(rec.title + x + ':' + y) % 4;
    if (v === 0) continue;
    px(ctx, 4 + x * 3, 4 + y * 3, 3, 3, [0, a, b, c][v]);
  }
  px(ctx, 0, 0, 32, 1, 28); px(ctx, 0, 31, 32, 1, 24);
  if (rec.cover_key) {
    const img = new Image(); img.src = `covers/${encodeURIComponent(rec.cover_key)}.png`;
    img.onload = () => { ctx.imageSmoothingEnabled = false; ctx.drawImage(img, 0, 0, 32, 32); wear(ctx, cond); };
  }
  wear(ctx, cond);
}
function wear(ctx, cond) {
  const n = { mint: 0, vg_plus: 2, vg: 4, good: 7, poor: 12 }[cond] || 0;
  for (let i = 0; i < n; i++) { const h = hash('w' + i + cond); px(ctx, h % 30, (h >> 8) % 30, 2, 1, 27); }
}

// Main scene: 320x180 logical pixels, scaled up with CSS (pixelated). Cosmetic only.
const scr = $('screen'), sctx = scr.getContext('2d');
sctx.imageSmoothingEnabled = false;
function queueAnim(a) {
  if (a.type === 'buy') S.anim.push({ kind: 'buy', t: 0, len: 70 });
  if (a.type === 'goal_claimed') S.anim.push({ kind: 'goal', t: 0, len: 50 });
  if (a.type === 'game_over') S.anim.push({ kind: 'over', t: 0, len: 90 });
  if (S.anim.length > 6) S.anim.splice(0, S.anim.length - 6);
}
let frame = 0;
function disc(ctx, cx, cy, r, spin, body, label) {
  for (let y = -r; y <= r; y++) for (let x = -r; x <= r; x++) {
    const d = Math.sqrt(x * x + y * y); if (d > r) continue;
    let c = body;
    if (d < r * 0.35) c = label;
    else if (d < r - 1 && Math.floor(d) % 3 === 0) c = 1;
    const ang = Math.atan2(y, x) + spin;                       // moving highlight sells the rotation
    if (d > r * 0.4 && Math.cos(ang * 2) > 0.92) c = 27;
    px(ctx, Math.round(cx + x), Math.round(cy + y), 1, 1, c);
  }
  px(ctx, cx, cy, 1, 1, 24);
}
function scene() {
  frame++;
  const c = sctx;
  px(c, 0, 0, 320, 180, 0);
  for (let i = 0; i < 18; i++) px(c, (i * 37 + frame / 6) % 320 | 0, (i * 53) % 90, 1, 1, i % 3 ? 3 : 19);   // dust/stars
  px(c, 0, 120, 320, 60, 30); for (let x = 0; x < 320; x += 20) px(c, x, 120, 1, 60, 16);                    // wood floor
  px(c, 0, 118, 320, 3, 31);
  // crate row
  const slots = (S.shopRows || []);
  for (let i = 0; i < 6; i++) {
    const x = 14 + i * 50, filled = slots.some((s) => s.slot === i);
    px(c, x, 96, 42, 26, 30); px(c, x, 96, 42, 2, 31); px(c, x, 120, 42, 2, 24);
    if (filled) for (let k = 0; k < 5; k++) px(c, x + 4 + k * 7, 82 - (k % 2) * 3, 5, 16, [13, 6, 10, 18, 22][(k + i) % 5]);
  }
  // spinning record
  const cur = S.room && S.room.status === 'active';
  disc(c, 160, 46, 28, frame * (cur ? 0.15 : 0.04), 24, 14);
  // animations
  const an = S.anim[0];
  if (an) {
    an.t++; const k = an.t / an.len;
    if (an.kind === 'buy') { px(c, 120 + k * 120, 16 + Math.sin(k * 3.1) * -8, 24, 24, 29); px(c, 124 + k * 120, 20 + Math.sin(k * 3.1) * -8, 16, 16, 18); }
    if (an.kind === 'goal') { for (let i = 0; i < 24; i++) px(c, 160 + Math.cos(i) * k * 90, 60 + Math.sin(i * 1.7) * k * 50, 2, 2, [18, 22, 10, 6][i % 4]); }
    if (an.kind === 'over') { px(c, 0, 0, 320, (k * 180) | 0, 1); }
    if (an.t >= an.len) S.anim.shift();
  }
  requestAnimationFrame(scene);
}
scr.style.width = '640px'; scr.style.height = '360px';
requestAnimationFrame(scene);

// ---------- boot ----------
(async function boot() {
  const saved = store.get();
  if (saved) {
    Object.assign(S, { token: saved.token, refresh: saved.refresh, uid: saved.uid, name: saved.name });
    try { await get('players?select=id&limit=1'); enterLobby(); return; }
    catch { if (await refreshSession()) { enterLobby(); return; } }
  }
  show('auth');
})();
