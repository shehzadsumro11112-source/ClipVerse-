#!/usr/bin/env node
// ClipVerse R2 -> Oracle archiver. Runs every hour from cron on the Oracle server.
// When the R2 bucket is bigger than LIMIT_GB, the OLDEST videos are copied to the Oracle server (VIDEOS_DIR),
// the posts in Firestore are switched to the Oracle link, and only then the file is deleted from R2
// (until the bucket is back under TARGET_GB). No npm packages needed (Node 18+).
//   node archive.js            -> normal run (what cron does)
//   node archive.js --status   -> only shows how full R2 is
//   node archive.js --dry      -> shows what would be moved, changes nothing
//   node archive.js --check    -> tests the R2 keys and the Firebase login (used by setup.sh)
'use strict';
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { Readable } = require('stream');
const { pipeline } = require('stream/promises');
const { execFileSync } = require('child_process');

const HOME = __dirname;
const GB = 1024 ** 3;

// ---------- settings (.env next to this file) ----------
function loadEnv() {
  const f = path.join(HOME, '.env');
  const out = {};
  if (fs.existsSync(f)) {
    for (const line of fs.readFileSync(f, 'utf8').split('\n')) {
      const m = line.match(/^\s*([A-Z0-9_]+)\s*=\s*(.*)\s*$/);
      if (m) out[m[1]] = m[2].replace(/^['"]|['"]$/g, '');
    }
  }
  return Object.assign(out, process.env);
}
const env = loadEnv();
const clean = v => String(v || '').trim().replace(/^[\s\[\]"']+|[\s\[\]"']+$/g, '');
const C = {
  account: clean(env.R2_ACCOUNT_ID), bucket: clean(env.R2_BUCKET), publicUrl: clean(env.R2_PUBLIC_URL).replace(/\/+$/, ''),
  keyId: clean(env.R2_ACCESS_KEY_ID), secret: clean(env.R2_SECRET_ACCESS_KEY),
  videosDir: clean(env.VIDEOS_DIR), oracleUrl: clean(env.ORACLE_URL || 'https://clipverse.duckdns.org').replace(/\/+$/, ''),
  limit: Number(env.LIMIT_GB || 9) * GB, target: Number(env.TARGET_GB || 7) * GB,
  endpoint: clean(env.R2_ENDPOINT), // only for tests
  firestoreBase: clean(env.FIRESTORE_BASE) // only for tests
};
[['account', 32], ['keyId', 32], ['secret', 64]].forEach(([n, len]) => {
  const m = C[n].match(new RegExp('[0-9a-fA-F]{' + len + '}'));
  if (m && C[n].length !== len) C[n] = m[0];
});
const host = C.endpoint ? new URL(C.endpoint).host : C.account + '.r2.cloudflarestorage.com';
const scheme = C.endpoint ? new URL(C.endpoint).protocol : 'https:';

function log(...a) { console.log(new Date().toISOString().replace('T', ' ').slice(0, 19), ...a); }

// ---------- R2 (S3 API, signature v4 in the link) ----------
const sha = s => crypto.createHash('sha256').update(s).digest('hex');
const hmac = (k, s) => crypto.createHmac('sha256', k).update(s).digest();
const enc = s => encodeURIComponent(s).replace(/[!'()*]/g, c => '%' + c.charCodeAt(0).toString(16).toUpperCase());
function signed(method, key, extra = {}) {
  const now = new Date();
  const amz = now.toISOString().replace(/[-:]|\.\d{3}/g, '');
  const day = amz.slice(0, 8);
  const scope = day + '/auto/s3/aws4_request';
  const p = '/' + [C.bucket, ...(key ? key.split('/') : [])].map(enc).join('/');
  const q = Object.assign({}, extra, {
    'X-Amz-Algorithm': 'AWS4-HMAC-SHA256', 'X-Amz-Credential': C.keyId + '/' + scope,
    'X-Amz-Date': amz, 'X-Amz-Expires': '3600', 'X-Amz-SignedHeaders': 'host'
  });
  const query = Object.keys(q).sort().map(k => enc(k) + '=' + enc(q[k])).join('&');
  const canonical = [method, p, query, 'host:' + host + '\n', 'host', 'UNSIGNED-PAYLOAD'].join('\n');
  const toSign = ['AWS4-HMAC-SHA256', amz, scope, sha(canonical)].join('\n');
  const sk = hmac(hmac(hmac(hmac('AWS4' + C.secret, day), 'auto'), 's3'), 'aws4_request');
  return scheme + '//' + host + p + '?' + query + '&X-Amz-Signature=' + hmac(sk, toSign).toString('hex');
}
const tag = (xml, t) => [...xml.matchAll(new RegExp('<' + t + '>([\\s\\S]*?)</' + t + '>', 'g'))].map(m => m[1]);
const unxml = s => s.replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&apos;/g, "'");
async function listAll() {
  const out = [];
  let token = '';
  do {
    const q = { 'list-type': '2', 'max-keys': '1000' };
    if (token) q['continuation-token'] = token;
    const r = await fetch(signed('GET', '', q));
    const x = await r.text();
    if (!r.ok) throw new Error('R2 list failed (' + r.status + '): ' + x.slice(0, 300));
    for (const c of tag(x, 'Contents')) {
      out.push({ key: unxml(tag(c, 'Key')[0] || ''), size: Number(tag(c, 'Size')[0] || 0), time: Date.parse(tag(c, 'LastModified')[0] || '') || 0 });
    }
    token = (tag(x, 'IsTruncated')[0] === 'true') ? unxml(tag(x, 'NextContinuationToken')[0] || '') : '';
  } while (token);
  return out;
}
async function download(key, file) {
  const r = await fetch(signed('GET', key));
  if (!r.ok || !r.body) throw new Error('R2 download failed (' + r.status + ')');
  await pipeline(Readable.fromWeb(r.body), fs.createWriteStream(file));
}
async function remove(key) {
  const r = await fetch(signed('DELETE', key), { method: 'DELETE' });
  if (!r.ok && r.status !== 404) throw new Error('R2 delete failed (' + r.status + ')');
}

// ---------- Firestore (REST with the service account) ----------
function serviceAccount() {
  let raw = clean(env.FIREBASE_SERVICE_ACCOUNT);
  const f = path.join(HOME, 'service-account.json');
  if (fs.existsSync(f)) raw = fs.readFileSync(f, 'utf8').trim();
  if (!raw.startsWith('{')) { try { raw = Buffer.from(raw, 'base64').toString('utf8'); } catch (e) {} }
  const sa = JSON.parse(raw);
  sa.private_key = String(sa.private_key || '').replace(/\\n/g, '\n');
  return sa;
}
let tokenCache = null;
async function accessToken() {
  if (tokenCache && tokenCache.exp > Date.now() + 60000) return tokenCache.token;
  if (C.firestoreBase) return 'test';
  const sa = serviceAccount();
  const b64 = o => Buffer.from(JSON.stringify(o)).toString('base64url');
  const now = Math.floor(Date.now() / 1000);
  const head = b64({ alg: 'RS256', typ: 'JWT' });
  const body = b64({ iss: sa.client_email, scope: 'https://www.googleapis.com/auth/datastore', aud: 'https://oauth2.googleapis.com/token', iat: now, exp: now + 3600 });
  const sig = crypto.createSign('RSA-SHA256').update(head + '.' + body).sign(sa.private_key).toString('base64url');
  const r = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: 'grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=' + head + '.' + body + '.' + sig
  });
  const j = await r.json().catch(() => ({}));
  if (!j.access_token) throw new Error('Firebase login failed: ' + JSON.stringify(j).slice(0, 200));
  tokenCache = { token: j.access_token, exp: Date.now() + 3500 * 1000 };
  return j.access_token;
}
let projectId = '';
function fsBase() {
  if (C.firestoreBase) return C.firestoreBase;
  if (!projectId) projectId = serviceAccount().project_id;
  return 'https://firestore.googleapis.com/v1/projects/' + projectId + '/databases/(default)/documents';
}
async function fsCall(url, opt = {}) {
  const r = await fetch(url, Object.assign({}, opt, { headers: { Authorization: 'Bearer ' + await accessToken(), 'Content-Type': 'application/json' } }));
  const t = await r.text();
  if (!r.ok) throw new Error('Firestore ' + r.status + ': ' + t.slice(0, 300));
  return t ? JSON.parse(t) : {};
}
// all posts whose `field` (url or sound.url) is exactly this link
async function findDocs(field, value) {
  const res = await fsCall(fsBase() + ':runQuery', {
    method: 'POST',
    body: JSON.stringify({ structuredQuery: { from: [{ collectionId: 'videos' }], where: { fieldFilter: { field: { fieldPath: field }, op: 'EQUAL', value: { stringValue: value } } } } })
  });
  return (Array.isArray(res) ? res : []).map(x => x.document).filter(Boolean);
}
async function setField(doc, field, value) {
  // sound is a map: only its url changes, the rest of the map is kept
  let fields;
  if (field === 'sound.url') {
    const m = JSON.parse(JSON.stringify(((doc.fields || {}).sound || {}).mapValue || { fields: {} }));
    m.fields = m.fields || {};
    m.fields.url = { stringValue: value };
    fields = { sound: { mapValue: m } };
  } else fields = { [field]: { stringValue: value } };
  const name = doc.name.replace(/^.*\/documents\//, '');
  await fsCall(fsBase() + '/' + name + '?updateMask.fieldPaths=' + encodeURIComponent(field === 'sound.url' ? 'sound' : field), {
    method: 'PATCH', body: JSON.stringify({ fields })
  });
}

// ---------- main ----------
const gb = n => (n / GB).toFixed(2) + ' GB';
async function main() {
  const mode = process.argv[2] || '';
  const missing = ['account', 'bucket', 'publicUrl', 'keyId', 'secret'].filter(k => !C[k]);
  if (missing.length) throw new Error('Missing in .env: ' + missing.join(', '));
  // keep the log small
  try { const lf = path.join(HOME, 'archive.log'); if (fs.statSync(lf).size > 2 * 1024 * 1024) fs.renameSync(lf, lf + '.old'); } catch (e) {}
  const all = await listAll();
  const total = all.reduce((s, o) => s + o.size, 0);
  log('R2: ' + all.length + ' files, ' + gb(total) + ' used (move at ' + gb(C.limit) + ', down to ' + gb(C.target) + ')');
  if (mode === '--status') return;
  if (mode === '--check') {
    await findDocs('url', 'https://check.invalid/none.mp4');
    log('Firebase OK. Videos folder: ' + (C.videosDir && fs.existsSync(C.videosDir) ? C.videosDir : 'NOT FOUND (' + C.videosDir + ')'));
    return;
  }
  if (total < C.limit) { log('Nothing to do.'); return; }
  if (!C.videosDir || !fs.existsSync(C.videosDir)) throw new Error('VIDEOS_DIR not found: ' + C.videosDir);

  // free disk on Oracle: keep at least 3 GB free
  let free = Infinity;
  try { const st = fs.statfsSync(C.videosDir); free = st.bavail * st.bsize; } catch (e) {}
  const videos = all.filter(o => /\.mp4$/i.test(o.key)).sort((a, b) => a.time - b.time);
  let left = total, moved = 0;
  const logFile = path.join(HOME, 'moved.csv');
  for (const o of videos) {
    if (left <= C.target) break;
    if (free - o.size < 3 * GB) { log('STOP: the Oracle disk is almost full (' + gb(free) + ' free).'); break; }
    const name = o.key.replace(/^videos\//, '').replace(/[^A-Za-z0-9._-]+/g, '_');
    const dest = path.join(C.videosDir, name);
    const r2Link = C.publicUrl + '/' + o.key;
    const newLink = C.oracleUrl + '/uploads/videos/' + name;
    if (mode === '--dry') { log('would move', o.key, gb(o.size), '->', newLink); left -= o.size; continue; }
    try {
      // 1) copy and check the size
      if (!(fs.existsSync(dest) && fs.statSync(dest).size === o.size)) {
        const tmp = dest + '.part';
        await download(o.key, tmp);
        if (fs.statSync(tmp).size !== o.size) { fs.unlinkSync(tmp); throw new Error('size mismatch after download'); }
        fs.renameSync(tmp, dest);
        fs.chmodSync(dest, 0o644);
      }
      // poster picture for the website (name.jpg), if ffmpeg is there
      try { execFileSync('ffmpeg', ['-y', '-loglevel', 'error', '-ss', '1', '-i', dest, '-frames:v', '1', '-vf', 'scale=480:-2', dest.replace(/\.mp4$/i, '.jpg')], { timeout: 60000, stdio: 'ignore' }); } catch (e) {}
      // 2) switch the posts to the Oracle link (url + "use this sound" links)
      let changed = 0;
      for (const field of ['url', 'sound.url']) {
        for (const d of await findDocs(field, r2Link)) { await setField(d, field, newLink); changed++; }
      }
      // 3) only now delete from R2
      await remove(o.key);
      fs.appendFileSync(logFile, [new Date().toISOString(), o.key, o.size, newLink, changed].join(',') + '\n');
      left -= o.size; free -= o.size; moved++;
      log('moved', o.key, gb(o.size), '(' + changed + ' posts updated)');
    } catch (e) {
      log('FAILED', o.key, e.message, '- it stays on R2, will try again next hour');
    }
  }
  log('Done: ' + moved + ' moved, R2 now about ' + gb(left));
}
main().catch(e => { log('ERROR', e.message); process.exitCode = 1; });
