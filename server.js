'use strict';
/*
 * ABSEN — Area Bebas Seni
 * Server statis + API tiket (Supabase) + email tautan (Resend).
 * Tanpa dependency: hanya modul bawaan Node dan fetch.
 */
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

/* .env sederhana, opsional (kalau ada) */
const ENVFILE = fs.existsSync(path.join(__dirname, '.env'));
try {
  fs.readFileSync(path.join(__dirname, '.env'), 'utf8').split(/\r?\n/).forEach(function (line) {
    const m = /^\s*([A-Za-z0-9_]+)\s*=\s*(.*)$/.exec(line);
    if (!m) return;
    let v = m[2].trim();
    if ((v[0] === '"' && v[v.length - 1] === '"') || (v[0] === "'" && v[v.length - 1] === "'")) v = v.slice(1, -1);
    if (!process.env[m[1]]) process.env[m[1]] = v;
  });
} catch (e) { /* tanpa .env */ }

const PORT = Number(process.env.PORT || 8080);
const ROOT = __dirname;
const SUPABASE = (process.env.SUPABASE_URL || '').replace(/\/+$/, '');
const SKEY = process.env.SUPABASE_SERVICE_ROLE_KEY || process.env.SUPABASE_SECRET_KEY || '';
const ANON = process.env.SUPABASE_ANON_KEY || process.env.SUPABASE_PUBLISHABLE_KEY || '';
const RKEY = process.env.RESEND_API_KEY || '';
const MAIL_FROM = process.env.MAIL_FROM || 'ABSEN <onboarding@resend.dev>';
const PUBLIC_ORIGIN = (process.env.PUBLIC_ORIGIN || '').replace(/\/+$/, '');
const XENDIT_TOKEN = process.env.XENDIT_CALLBACK_TOKEN || '';
const MIDTRANS_KEY = process.env.MIDTRANS_SERVER_KEY || '';
const STORE = Boolean(SUPABASE && SKEY);

const TICKETS = {
  early: { type: 'Early Bird', amount: 65000 },
  regular: { type: 'Regular', amount: 95000 },
  vip: { type: 'VIP', amount: 175000 }
};
const METHODS = ['QRIS', 'Transfer bank', 'E-wallet'];
const AB = 'ACDEFGHJKLMNPQRSTUVWXYZ23456789';
const LOOKUP_MAX = 20;
const buckets = new Map();

function rnd(n) {
  let s = '';
  for (let i = 0; i < n; i++) s += AB[crypto.randomInt(AB.length)];
  return s;
}
function newToken() {
  return crypto.randomBytes(16).toString('hex');
}
function limit(key, max, win) {
  const now = Date.now();
  const arr = (buckets.get(key) || []).filter(function (t) { return now - t < win; });
  arr.push(now);
  buckets.set(key, arr);
  if (buckets.size > 5000) buckets.clear();
  return arr.length > max;
}
function same(a, b) {
  const A = Buffer.from(String(a));
  const B = Buffer.from(String(b));
  return A.length === B.length && crypto.timingSafeEqual(A, B);
}
function clean(v, n) {
  return String(v == null ? '' : v).replace(/\s+/g, ' ').trim().slice(0, n);
}
function esc(s) {
  return String(s).replace(/[&<>"']/g, function (c) {
    return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
  });
}
function json(res, code, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(code, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'Content-Length': Buffer.byteLength(body)
  });
  res.end(body);
}
function readBody(req) {
  return new Promise(function (resolve, reject) {
    let data = '';
    let size = 0;
    req.on('data', function (c) {
      size += c.length;
      if (size > 16000) { reject(new Error('terlalu besar')); req.destroy(); return; }
      data += c;
    });
    req.on('end', function () {
      try { resolve(JSON.parse(data || '{}')); } catch (e) { reject(new Error('json tidak terbaca')); }
    });
    req.on('error', reject);
  });
}
function originOf(req) {
  if (PUBLIC_ORIGIN) return PUBLIC_ORIGIN;
  const proto = String(req.headers['x-forwarded-proto'] || 'http').split(',')[0].trim();
  const host = String(req.headers['x-forwarded-host'] || req.headers.host || ('localhost:' + PORT)).split(',')[0].trim();
  return proto + '://' + host;
}

/* Dipakai webhook: tandai lunas di database, lalu kirim tautan tiket. */
async function markAndMail(req, res, inv, provider) {
  if (!STORE) return json(res, 503, { ok: false, demo: true });
  let r = null;
  try {
    r = await rpc('mark_paid', { p_invoice: inv });
  } catch (e) {
    console.error(provider + ' webhook:', e.message);
    if (notReady(e)) return json(res, 503, { ok: false, demo: true, error: NOT_READY });
    return json(res, 500, { ok: false, error: 'Gagal menandai lunas' });
  }
  if (!r || !r.ok) return json(res, 409, { ok: false, error: (r && r.error) || 'Reservasi tidak bisa dilunasi' });
  if (r.already) return json(res, 200, { ok: true, already: true, invoice: r.invoice });
  const row = {
    invoice: r.invoice, code: r.code, token: r.token, type: r.type, amount: r.amount,
    qty: r.qty, name: r.name, email: r.email, wa: r.wa, method: r.method, at: r.at
  };
  const link = originOf(req) + '/#pesanan/' + encodeURIComponent(row.invoice) + '/' + row.token;
  let mailed = false;
  try { await mailTicket(row, link); mailed = true; } catch (e) { console.error('mail:', e.message); }
  return json(res, 200, { ok: true, mailed: mailed, invoice: row.invoice, provider: provider });
}

/* ---------- Supabase (REST, service role di server saja) ---------- */
/* Kunci lama (anon / service_role) itu JWT dan dibaca dari header Authorization.
   Kunci baru (sb_publishable_ / sb_secret_) bukan JWT: cukup di header apikey,
   kalau dikirim sebagai Bearer malah ditolak. */
function keyHeaders(key) {
  const h = { apikey: key };
  if (String(key).slice(0, 3) === 'eyJ') h.Authorization = 'Bearer ' + key;
  return h;
}
async function db(pathname, opt) {
  opt = opt || {};
  const r = await fetch(SUPABASE + '/rest/v1/' + pathname, {
    method: opt.method || 'GET',
    headers: Object.assign(keyHeaders(SKEY), {
      'Content-Type': 'application/json',
      Accept: 'application/json'
    }, opt.headers || {}),
    body: opt.body,
    cache: 'no-store'
  });
  const txt = await r.text();
  if (!r.ok) throw new Error('db ' + r.status + ' ' + txt.slice(0, 300));
  return txt ? JSON.parse(txt) : null;
}
async function rpc(fn, body) {
  const r = await fetch(SUPABASE + '/rest/v1/rpc/' + fn, {
    method: 'POST',
    headers: {
      apikey: SKEY,
      Authorization: 'Bearer ' + SKEY,
      'Content-Type': 'application/json',
      Accept: 'application/json'
    },
    body: JSON.stringify(body || {}),
    cache: 'no-store'
  });
  const txt = await r.text();
  if (!r.ok) throw new Error('rpc ' + fn + ' ' + r.status + ' ' + txt.slice(0, 300));
  return txt ? JSON.parse(txt) : null;
}
async function byInvoice(inv) {
  const rows = await db('orders?invoice=eq.' + encodeURIComponent(inv) + '&select=*&limit=1');
  return rows && rows[0] ? rows[0] : null;
}
async function byEmail(email) {
  return await db('orders?email=eq.' + encodeURIComponent(email) + '&is_paid=eq.true&select=*&order=created_at.desc&limit=' + LOOKUP_MAX) || [];
}

/* Tabel/fungsi belum dibuat (supabase/schema.sql + content.sql belum dijalankan).
   Dibedakan dari error lain, supaya situs jatuh ke mode demo, bukan error. */
function notReady(e) {
  const m = String(e && e.message || '');
  /* PGRST205/202 = PostgREST tidak menemukan tabel/fungsi; 42P01/42883 = Postgres
     bilang "does not exist" (mis. relation "public.tickets" does not exist). */
  return m.indexOf('PGRST205') >= 0 || m.indexOf('PGRST202') >= 0 ||
    m.indexOf('42P01') >= 0 || m.indexOf('42883') >= 0 ||
    m.indexOf('42501') >= 0 || m.indexOf('permission denied') >= 0 ||
    m.indexOf('does not exist') >= 0 ||
    m.indexOf('Could not find the table') >= 0 || m.indexOf('Could not find the function') >= 0;
}
const NOT_READY = 'Database belum disiapkan: jalankan supabase/schema.sql lalu supabase/content.sql di SQL Editor';

/* Cek sekali per menit apakah tabelnya sudah ada, buat /api/health. */
let readyAt = 0, readyVal = false;
async function dbReady() {
  if (!STORE) return false;
  if (Date.now() - readyAt < 60000) return readyVal;
  try { await db('artists?select=id&limit=1'); readyVal = true; }
  catch (e) { readyVal = false; }
  readyAt = Date.now();
  return readyVal;
}

/* ---------- Email (Resend) ---------- */
async function sendMail(to, subject, html, text) {
  if (!RKEY) throw new Error('resend key kosong');
  const r = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + RKEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ from: MAIL_FROM, to: [to], subject: subject, html: html, text: text })
  });
  if (!r.ok) throw new Error('mail ' + r.status + ' ' + (await r.text()).slice(0, 200));
}
function mailTicket(order, link) {
  const html = '<!doctype html><html><body style="margin:0;padding:24px;background:#F6E7C8;font-family:ui-monospace,Menlo,Courier,monospace;color:#111">' +
    '<div style="max-width:520px;margin:0 auto;background:#FBF3E1;border:3px solid #111;padding:24px">' +
    '<p style="margin:0;font-size:12px;letter-spacing:.16em">ABSEN — AREA BEBAS SENI</p>' +
    '<h1 style="margin:12px 0 0;font-size:28px;line-height:1.1">Tiket kamu sudah lunas.</h1>' +
    '<p style="margin:12px 0 0;font-size:14px">Halo ' + esc(order.name) + ', tiket ' + esc(order.type) + ' untuk Sabtu, 14 Juni 2026 sudah dibayar.</p>' +
    '<p style="margin:16px 0 0;font-size:13px">Kode booking: <b>' + esc(order.code) + '</b><br>No. invoice: <b>' + esc(order.invoice) + '</b><br>Total: <b>Rp ' + Number(order.amount).toLocaleString('id-ID') + '</b></p>' +
    '<p style="margin:20px 0 0"><a href="' + esc(link) + '" style="display:inline-block;padding:12px 18px;background:#1F3BD1;color:#F6E7C8;text-decoration:none;border:2px solid #111;font-weight:bold">Buka tiket + QR</a></p>' +
    '<p style="margin:16px 0 0;font-size:12px;color:#3A3428">Jangan bagikan tautan ini. Unduh PDF tiketnya dari halaman itu, atau tunjukkan QR-nya di pintu masuk Hall B.</p>' +
    '<p style="margin:16px 0 0;font-size:12px;color:#3A3428">Kalau kamu tidak merasa membeli tiket ini, abaikan email ini.</p>' +
    '</div></body></html>';
  const text = 'ABSEN — tiket kamu sudah lunas.\n\n' + order.name + ' · ' + order.type + ' · ' + order.qty + ' tiket\n' +
    'Kode booking: ' + order.code + '\nInvoice: ' + order.invoice + '\nTotal: Rp ' + Number(order.amount).toLocaleString('id-ID') + '\n\n' +
    'Buka tiket + QR: ' + link + '\n\nJangan bagikan tautan ini.';
  return sendMail(order.email, 'Tiket ABSEN kamu — ' + order.code, html, text);
}
function mailLinks(email, rows, base) {
  const items = rows.map(function (o) {
    return '<li style="margin:0 0 12px"><a href="' + esc(base + '/#pesanan/' + encodeURIComponent(o.invoice) + '/' + o.token) + '" style="color:#1F3BD1">' +
      esc(o.type) + ' · ' + esc(o.invoice) + ' · ' + esc(o.code) + '</a></li>';
  }).join('');
  const html = '<!doctype html><html><body style="margin:0;padding:24px;background:#F6E7C8;font-family:ui-monospace,Menlo,Courier,monospace;color:#111">' +
    '<div style="max-width:520px;margin:0 auto;background:#FBF3E1;border:3px solid #111;padding:24px">' +
    '<p style="margin:0;font-size:12px;letter-spacing:.16em">ABSEN — AREA BEBAS SENI</p>' +
    '<h1 style="margin:12px 0 0;font-size:24px;line-height:1.15">Tiket yang tersimpan di email ini.</h1>' +
    '<ul style="margin:16px 0 0;padding:0 0 0 18px;font-size:14px">' + items + '</ul>' +
    '<p style="margin:16px 0 0;font-size:12px;color:#3A3428">Jangan bagikan tautannya. Kalau bukan kamu yang meminta, abaikan email ini.</p>' +
    '</div></body></html>';
  const text = 'Tiket ABSEN di email ini:\n\n' + rows.map(function (o) {
    return o.type + ' · ' + o.invoice + ' · ' + o.code + '\n' + base + '/#pesanan/' + encodeURIComponent(o.invoice) + '/' + o.token;
  }).join('\n\n');
  return sendMail(email, 'Tiket ABSEN kamu', html, text);
}

/* ---------- API ---------- */
async function api(req, res, url) {
  const ip = String(req.headers['x-forwarded-for'] || req.socket.remoteAddress || 'ip').split(',')[0].trim();

  /* Kunci anon memang publik (dipakai browser buat baca konten published).
     service role key tidak pernah keluar dari server ini. */
  if (url.pathname === '/api/config' && (req.method === 'GET' || req.method === 'HEAD')) {
    return json(res, 200, {
      ok: Boolean(SUPABASE && ANON),
      url: SUPABASE,
      anon: ANON
    });
  }

  if (url.pathname === '/api/health') {
    const ready = await dbReady();
    return json(res, 200, {
      ok: ready,
      store: STORE,
      setup: ready,
      mail: Boolean(RKEY),
      anon: Boolean(ANON),
      missing: [!SUPABASE && 'SUPABASE_URL', !SKEY && 'SUPABASE_SERVICE_ROLE_KEY', !ANON && 'SUPABASE_ANON_KEY'].filter(Boolean),
      missingMail: [!RKEY && 'RESEND_API_KEY'].filter(Boolean)
    });
  }

  /* Tahan 1 tiket 15 menit (is_booked = true). Stok dicek di database. */
  if (url.pathname === '/api/reserve' && req.method === 'POST') {
    if (!STORE) return json(res, 503, { ok: false, demo: true, error: 'Penyimpanan tiket belum aktif' });
    if (limit('new:' + ip, 20, 3600e3)) return json(res, 429, { ok: false, error: 'Terlalu banyak percobaan, coba lagi nanti' });

    let b;
    try { b = await readBody(req); } catch (e) { return json(res, 400, { ok: false, error: 'Data tidak terbaca' }); }
    const ticket = clean(b.ticket, 20).toLowerCase();
    if (!TICKETS[ticket]) return json(res, 400, { ok: false, error: 'Tiket tidak dikenal' });

    let r = null;
    try {
      /* Data pembeli diisi nanti di /api/contact; di sini cuma tiketnya yang ditahan. */
      r = await rpc('reserve_ticket', { p_ticket: ticket, p_name: '', p_email: '', p_wa: '', p_method: '' });
    } catch (e) {
      console.error('reserve:', e.message);
      if (notReady(e)) return json(res, 503, { ok: false, demo: true, error: NOT_READY });
      return json(res, 500, { ok: false, error: 'Gagal menyimpan tiket' });
    }
    if (!r || !r.ok) return json(res, 409, { ok: false, error: (r && r.error) || 'Tiket tidak tersedia' });
    return json(res, 200, {
      ok: true, invoice: r.invoice, token: r.token, expires_at: r.expires_at, booked_at: r.booked_at,
      type: r.type, amount: r.amount, qty: r.qty
    });
  }

  /* Simpan data pembeli di reservasi yang masih ditahan (langkah 1 -> 2). */
  if (url.pathname === '/api/contact' && req.method === 'POST') {
    if (!STORE) return json(res, 503, { ok: false, demo: true, error: 'Penyimpanan tiket belum aktif' });
    if (limit('contact:' + ip, 40, 3600e3)) return json(res, 429, { ok: false, error: 'Terlalu banyak, coba lagi nanti' });

    let b;
    try { b = await readBody(req); } catch (e) { return json(res, 400, { ok: false, error: 'Data tidak terbaca' }); }
    const inv = clean(b.invoice, 40);
    const tok = clean(b.token, 64);
    const name = clean(b.name, 60);
    const email = clean(b.email, 120).toLowerCase();
    const wa = clean(b.wa, 24);
    const method = clean(b.method, 20);
    if (!inv || !tok) return json(res, 400, { ok: false, error: 'Tiket tidak dikenal' });
    if (name.length < 2) return json(res, 400, { ok: false, error: 'Nama belum diisi' });
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) return json(res, 400, { ok: false, error: 'Email belum benar' });
    if (wa.replace(/\D/g, '').length < 8) return json(res, 400, { ok: false, error: 'Nomor WhatsApp belum benar' });
    if (METHODS.indexOf(method) < 0) return json(res, 400, { ok: false, error: 'Metode tidak dikenal' });

    try {
      await db('orders?invoice=eq.' + encodeURIComponent(inv) + '&token=eq.' + encodeURIComponent(tok) + '&is_paid=eq.false', {
        method: 'PATCH',
        headers: { Prefer: 'return=representation' },
        body: JSON.stringify({ name: name, email: email, wa: wa, method: method })
      });
    } catch (e) {
      console.error('contact:', e.message);
      if (notReady(e)) return json(res, 503, { ok: false, demo: true, error: NOT_READY });
      return json(res, 500, { ok: false, error: 'Data belum tersimpan' });
    }
    return json(res, 200, { ok: true });
  }

  /* Webhook pembayaran: satu-satunya yang boleh menandai is_paid = true. */
  if (url.pathname === '/api/webhook/xendit' && req.method === 'POST') {
    if (!XENDIT_TOKEN) return json(res, 503, { ok: false, error: 'Webhook Xendit belum disetel (XENDIT_CALLBACK_TOKEN kosong)' });
    if (!same(String(req.headers['x-callback-token'] || ''), XENDIT_TOKEN)) {
      return json(res, 401, { ok: false, error: 'Callback token salah' });
    }
    let b;
    try { b = await readBody(req); } catch (e) { return json(res, 400, { ok: false, error: 'Data tidak terbaca' }); }
    const inv = clean(b.external_id, 40);
    const status = String(b.status || '').toUpperCase();
    if (!inv) return json(res, 400, { ok: false, error: 'external_id kosong' });
    if (status !== 'PAID' && status !== 'SETTLED') return json(res, 200, { ok: true, ignored: status });
    return await markAndMail(req, res, inv, 'Xendit');
  }

  if (url.pathname === '/api/webhook/midtrans' && req.method === 'POST') {
    if (!MIDTRANS_KEY) return json(res, 503, { ok: false, error: 'Webhook Midtrans belum disetel (MIDTRANS_SERVER_KEY kosong)' });
    let b;
    try { b = await readBody(req); } catch (e) { return json(res, 400, { ok: false, error: 'Data tidak terbaca' }); }
    const order = String(b.order_id || '');
    const code = String(b.status_code || '');
    const gross = String(b.gross_amount || '');
    const sig = String(b.signature_key || '');
    if (!order || !sig) return json(res, 400, { ok: false, error: 'Data webhook kurang' });
    const want = crypto.createHash('sha512').update(order + code + gross + MIDTRANS_KEY).digest('hex');
    if (!same(sig.toLowerCase(), want)) return json(res, 401, { ok: false, error: 'Signature salah' });
    const status = String(b.transaction_status || '');
    const fraud = String(b.fraud_status || '');
    if (!(status === 'settlement' || (status === 'capture' && fraud === 'accept'))) {
      return json(res, 200, { ok: true, ignored: status });
    }
    return await markAndMail(req, res, order, 'Midtrans');
  }

  /* Lepas reservasi sebelum dibayar (batalkan / waktu 15 menit habis). */
  if (url.pathname === '/api/release' && req.method === 'POST') {
    if (!STORE) return json(res, 503, { ok: false, demo: true });
    let b;
    try { b = await readBody(req); } catch (e) { return json(res, 400, { ok: false }); }
    const inv = clean(b.invoice, 40);
    const tok = clean(b.token, 64);
    if (inv && tok) {
      try { await rpc('release_ticket', { p_invoice: inv, p_token: tok }); } catch (e) { console.error('release:', e.message); }
    }
    return json(res, 200, { ok: true });
  }

  const one = /^\/api\/orders\/([^/]+)$/.exec(url.pathname);
  if (one && req.method === 'GET') {
    if (!STORE) return json(res, 503, { ok: false, demo: true, error: 'Penyimpanan tiket belum aktif' });
    const inv = decodeURIComponent(one[1]);
    /* Token lebih baik lewat header daripada query, biar tidak nyangkut di log akses. */
    const tok = String(req.headers['x-ticket'] || url.searchParams.get('token') || '');
    let row;
    try { row = await byInvoice(inv); } catch (e) {
      if (notReady(e)) return json(res, 503, { ok: false, demo: true, error: NOT_READY });
      return json(res, 500, { ok: false, error: 'Gagal memuat tiket' });
    }
    if (!row || !tok || !same(tok, row.token)) return json(res, 404, { ok: false, error: 'Tautan tidak valid' });
    if (!row.is_paid) return json(res, 409, { ok: false, unpaid: true, booked: !!row.is_booked, expires_at: row.expires_at, error: 'Tiket belum dibayar' });
    return json(res, 200, { ok: true, order: row });
  }

  if (url.pathname === '/api/lookup' && req.method === 'POST') {
    if (limit('look:' + ip, 8, 3600e3)) return json(res, 429, { ok: false, error: 'Terlalu banyak, coba lagi nanti' });
    let b;
    try { b = await readBody(req); } catch (e) { return json(res, 400, { ok: false, error: 'Data tidak terbaca' }); }
    const email = clean(b.email, 120).toLowerCase();
    await new Promise(function (r) { setTimeout(r, 450); });
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) return json(res, 200, { ok: true });

    /* Buka tiket tanpa email: email + kode booking. Kode ada di tiket/PDF.
       Dibuat karena email (Resend) boleh menyusul; tautannya langsung dibuka. */
    const code = clean(b.code, 16).toUpperCase();
    if (code) {
      if (!STORE) return json(res, 503, { ok: false, demo: true, error: 'Penyimpanan tiket belum aktif' });
      if (!/^AB26-[A-Z0-9]{4}$/.test(code)) return json(res, 200, { ok: false, wrong: true });
      if (limit('look-code:' + ip, 12, 3600e3)) return json(res, 200, { ok: false, busy: true });
      try {
        const rows = await db('orders?email=eq.' + encodeURIComponent(email) + '&code=eq.' + encodeURIComponent(code) + '&is_paid=eq.true&select=invoice,token&limit=1');
        const row = rows && rows[0];
        if (row) return json(res, 200, { ok: true, link: originOf(req) + '/#pesanan/' + encodeURIComponent(row.invoice) + '/' + row.token });
      } catch (e) { console.error('lookup code:', e.message); }
      return json(res, 200, { ok: false, wrong: true });
    }

    if (!STORE) return json(res, 503, { ok: false, demo: true, error: 'Penyimpanan tiket belum aktif' });
    if (!RKEY) return json(res, 503, { ok: false, mail: false, error: 'Layanan email belum aktif' });
    if (limit('look-mail:' + email, 4, 3600e3)) return json(res, 200, { ok: true });
    try {
      const rows = await byEmail(email);
      if (rows.length) await mailLinks(email, rows, originOf(req));
    } catch (e) { console.error('lookup:', e.message); }
    return json(res, 200, { ok: true });
  }

  return json(res, 404, { ok: false, error: 'Endpoint tidak ada' });
}

/* ---------- File statis ---------- */
const TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.png': 'image/png',
  '.webp': 'image/webp',
  '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon',
  '.json': 'application/json; charset=utf-8',
  '.txt': 'text/plain; charset=utf-8',
  '.pdf': 'application/pdf',
  '.woff2': 'font/woff2',
  '.mp4': 'video/mp4'
};
const HIDDEN = ['server.js', 'Dockerfile', '.dockerignore', '.env', 'README.md', 'HANDOFF.md', 'supabase'];

function serve(req, res, url) {
  let p;
  try { p = decodeURIComponent(url.pathname); } catch (e) { p = '/'; }
  if (p.endsWith('/')) p += 'index.html';
  const rel = path.normalize(p).replace(/^([/\\])+/, '');
  if (rel.indexOf('..') >= 0 || rel.split(/[/\\]/)[0] === '.git' || HIDDEN.indexOf(rel.split(/[/\\]/)[0]) >= 0) {
    res.writeHead(403, { 'Content-Type': 'text/plain; charset=utf-8' });
    return res.end('Tidak boleh');
  }
  const file = path.join(ROOT, rel);
  if (!file.startsWith(ROOT + path.sep)) {
    res.writeHead(403, { 'Content-Type': 'text/plain; charset=utf-8' });
    return res.end('Tidak boleh');
  }
  fs.stat(file, function (err, st) {
    if (err || !st.isFile()) {
      res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
      return res.end('Tidak ditemukan');
    }
    const ext = path.extname(file).toLowerCase();
    res.writeHead(200, {
      'Content-Type': TYPES[ext] || 'application/octet-stream',
      'Cache-Control': ext === '.html' ? 'no-cache' : 'public, max-age=86400',
      'Content-Length': st.size
    });
    if (req.method === 'HEAD') return res.end();
    fs.createReadStream(file).pipe(res);
  });
}

const server = http.createServer(function (req, res) {
  let url;
  try { url = new URL(req.url, 'http://localhost'); } catch (e) { res.writeHead(400); return res.end(); }
  if (url.pathname.indexOf('/api/') === 0) {
    api(req, res, url).catch(function (e) {
      console.error('api:', e.message);
      try { json(res, 500, { ok: false, error: 'Server error' }); } catch (err) { }
    });
    return;
  }
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    res.writeHead(405, { 'Content-Type': 'text/plain; charset=utf-8' });
    return res.end('Metode tidak didukung');
  }
  serve(req, res, url);
});

server.listen(PORT, '0.0.0.0', function () {
  console.log('ABSEN di http://localhost:' + PORT);
  console.log('simpan tiket: ' + (STORE ? 'aktif' : 'belum aktif (SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY kosong)'));
  console.log('email tautan: ' + (RKEY ? 'aktif' : 'belum aktif (RESEND_API_KEY kosong)'));
  if (!STORE) {
    console.log('catatan: ' + (ENVFILE
      ? 'isi .env dengan SUPABASE_URL, SUPABASE_ANON_KEY, SUPABASE_SERVICE_ROLE_KEY'
      : 'tidak ada .env — salin .env.example jadi .env. Kunci yang diisi di app (API keys) cuma sampai ke situs yang di-publish, bukan ke Run lokal ini.'));
  }
});
