#!/usr/bin/env node
// ClipVerse R2 -> Oracle archiver (runs every hour from cron on the Oracle server). Holds NO keys:
// the website (Vercel /api/r2-archive) says which old videos to move and gives one-hour download links;
// this script copies them into VIDEOS_DIR, then tells the website "done" - the website checks the copy,
// switches the posts to the Oracle link and only then deletes the file from R2.
//   node archive.js            -> normal run (what cron does)
//   node archive.js --status   -> how full R2 is
'use strict';
const fs = require('fs');
const path = require('path');
const { Readable } = require('stream');
const { pipeline } = require('stream/promises');
const { execFileSync } = require('child_process');

const HOME = __dirname;
const env = {};
try { for (const l of fs.readFileSync(path.join(HOME, '.env'), 'utf8').split('\n')) { const m = l.match(/^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$/); if (m) env[m[1]] = m[2]; } } catch (e) {}
Object.assign(env, process.env);
const VIDEOS_DIR = env.VIDEOS_DIR || '';
const APIS = (env.ARCHIVE_API || 'https://clipverse.click/api/r2-archive,https://clipverse-pwa-v7.vercel.app/api/r2-archive').split(',');
const LIMIT = env.LIMIT_GB || '9', TARGET = env.TARGET_GB || '7';
const GB = 1024 ** 3, gb = n => (n / GB).toFixed(2) + ' GB';
const log = (...a) => console.log(new Date().toISOString().replace('T', ' ').slice(0, 19), ...a);

async function api(q, body) {
  let last;
  for (const base of APIS) {
    try {
      const r = await fetch(base + '?' + q, body ? { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) } : {});
      const j = await r.json().catch(() => ({ message: 'no answer (' + r.status + ')' }));
      if (!r.ok) throw Object.assign(new Error(j.message || ('HTTP ' + r.status)), { fatal: r.status === 403 || r.status === 409 || r.status === 404 });
      return j;
    } catch (e) { last = e; if (e.fatal) throw e; }
  }
  throw last;
}

async function main() {
  try { const lf = path.join(HOME, 'archive.log'); if (fs.statSync(lf).size > 2 * GB / 1024) fs.renameSync(lf, lf + '.old'); } catch (e) {}
  const mode = process.argv[2] || '';
  if (mode === '--status') {
    const s = await api('op=status');
    log('R2: ' + s.count + ' files, ' + gb(s.bytes) + ' used (moves start at ' + LIMIT + ' GB). Videos folder: ' + (fs.existsSync(VIDEOS_DIR) ? VIDEOS_DIR : 'NOT FOUND'));
    return;
  }
  if (!fs.existsSync(VIDEOS_DIR)) throw new Error('VIDEOS_DIR not found: ' + VIDEOS_DIR);
  const plan = await api('op=plan&limit=' + LIMIT + '&target=' + TARGET);
  log('R2 ' + gb(plan.total) + ': ' + plan.move.length + ' to move');
  let free = Infinity;
  try { const st = fs.statfsSync(VIDEOS_DIR); free = st.bavail * st.bsize; } catch (e) {}
  // only videos uploaded by the app (videos/...) move; files put on R2 by hand (ads etc.) are left alone
  for (const m of plan.move.filter(x => /^videos\//.test(x.key))) {
    if (free - m.size < 3 * GB) { log('STOP: the Oracle disk is almost full (' + gb(free) + ' free)'); break; }
    const dest = path.join(VIDEOS_DIR, m.name);
    try {
      if (!(fs.existsSync(dest) && fs.statSync(dest).size === m.size)) {
        const r = await fetch(m.get);
        if (!r.ok || !r.body) throw new Error('download failed (' + r.status + ')');
        await pipeline(Readable.fromWeb(r.body), fs.createWriteStream(dest + '.part'));
        if (fs.statSync(dest + '.part').size !== m.size) { fs.unlinkSync(dest + '.part'); throw new Error('size mismatch'); }
        fs.renameSync(dest + '.part', dest);
        fs.chmodSync(dest, 0o644);
      }
      try { execFileSync('ffmpeg', ['-y', '-loglevel', 'error', '-ss', '1', '-i', dest, '-frames:v', '1', '-vf', 'scale=480:-2', dest.replace(/\.mp4$/i, '.jpg')], { timeout: 60000, stdio: 'ignore' }); } catch (e) {}
      const d = await api('op=done', { key: m.key });
      free -= m.size;
      fs.appendFileSync(path.join(HOME, 'moved.csv'), [new Date().toISOString(), m.key, m.size, d.link, d.changed].join(',') + '\n');
      log('moved', m.key, gb(m.size), '(' + d.changed + ' posts updated)');
    } catch (e) { log('FAILED', m.key, e.message, '- stays on R2, next hour again'); }
  }
}
main().catch(e => { log('ERROR', e.message); process.exitCode = 1; });
