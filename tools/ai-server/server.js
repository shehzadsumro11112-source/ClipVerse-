#!/usr/bin/env node
// ClipVerse AI video tools on the Oracle server (ffmpeg + demucs). Holds NO keys.
// Runs on 127.0.0.1:8790; Caddy sends https://clipverse.duckdns.org/ai/* here.
//   GET  /ai/health                         -> { ok, ops }
//   POST /ai/jobs?op=stabilize|slowmo|vocals|novocals&ss=<sec>&dur=<sec>&factor=2|4   (body = the video / sound file)
//        Header Authorization: Bearer <Firebase ID token>                              -> { id }
//   GET  /ai/jobs/<id>                       -> { state: queued|running|done|error, progress, ahead, error }
//   GET  /ai/jobs/<id>/result                -> the finished file (mp4 or m4a)
'use strict';
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { spawn, execFileSync } = require('child_process');
const os = require('os');

const HOME = __dirname;
const PORT = parseInt(process.env.PORT || '8790', 10);
const PROJECT = 'clipverse-df27c';
const JOBS = path.join(HOME, 'jobs');
const BIN = path.join(HOME, 'bin');
process.env.PATH = BIN + ':' + path.join(HOME, 'venv', 'bin') + ':' + process.env.PATH;
const MAX_UPLOAD = 450 * 1024 * 1024;
// small server (1 GB RAM micro VM): smaller pictures, fewer threads and shorter clips, so the video server never runs out of memory
const SMALL = os.totalmem() < 2.5e9;
const LIMITS = SMALL ? { stabilize: 30, slowmo: 6, vocals: 0, novocals: 0 } : { stabilize: 60, slowmo: 10, vocals: 360, novocals: 360 };   // seconds of source
fs.mkdirSync(JOBS, { recursive: true });
const log = (...a) => console.log(new Date().toISOString().replace('T', ' ').slice(0, 19), ...a);

function has(cmd, args) { try { return execFileSync(cmd, args, { stdio: ['ignore', 'pipe', 'ignore'], timeout: 20000 }).toString(); } catch (e) { return ''; } }
const FILTERS = has('ffmpeg', ['-hide_banner', '-filters']);
const VIDSTAB = /vidstabdetect/.test(FILTERS);
const DEMUCS = fs.existsSync(path.join(HOME, 'venv', 'bin', 'demucs'));
const OPS = ['stabilize', 'slowmo'].concat(DEMUCS ? ['vocals', 'novocals'] : []);

// ---------- Firebase login check (signature, project, expiry)
let certs = { at: 0, map: null };
if (process.env.CV_TEST_CERTS) certs = { at: Infinity, map: JSON.parse(fs.readFileSync(process.env.CV_TEST_CERTS, 'utf8')) };   // local tests only
async function googleCerts() {
  if (certs.map && Date.now() - certs.at < 3600e3) return certs.map;
  const r = await fetch('https://www.googleapis.com/robot/v1/metadata/x509/securetoken@system.gserviceaccount.com');
  certs = { at: Date.now(), map: await r.json() };
  return certs.map;
}
async function uidOf(req) {
  try {
    const token = String(req.headers.authorization || '').replace(/^Bearer\s+/i, '');
    const [h, p, sig] = token.split('.');
    const head = JSON.parse(Buffer.from(h, 'base64url').toString());
    const pay = JSON.parse(Buffer.from(p, 'base64url').toString());
    const cert = (await googleCerts())[head.kid];
    if (!cert || head.alg !== 'RS256') return null;
    const ok = crypto.createVerify('RSA-SHA256').update(h + '.' + p).verify(cert, Buffer.from(sig, 'base64url'));
    if (!ok || pay.aud !== PROJECT || pay.iss !== 'https://securetoken.google.com/' + PROJECT || !pay.sub || pay.exp < Date.now() / 1000) return null;
    return String(pay.sub);
  } catch (e) { return null; }
}

// ---------- jobs (one at a time: the CPU is shared with the video server)
const jobs = new Map();
const queue = [];
let busy = false;

function run(cmd, args, onLine, cwd) {
  return new Promise((resolve, reject) => {
    const p = spawn(cmd, args, { cwd: cwd || HOME, stdio: ['ignore', 'pipe', 'pipe'] });
    let tail = '';
    const feed = d => { const s = d.toString(); tail = (tail + s).slice(-3000); if (onLine) s.split(/[\r\n]+/).forEach(l => l && onLine(l)); };
    p.stdout.on('data', feed); p.stderr.on('data', feed);
    const kill = setTimeout(() => p.kill('SIGKILL'), 40 * 60e3);
    p.on('error', e => { clearTimeout(kill); reject(e); });
    p.on('close', code => { clearTimeout(kill); code === 0 ? resolve() : reject(new Error(cmd + ' failed: ' + tail.split('\n').filter(Boolean).slice(-3).join(' | '))); });
  });
}
const probe = f => parseFloat(has('ffprobe', ['-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', f])) || 0;
// "-progress pipe:1" lines -> 0..1 of [len] seconds
const progressOf = (len, set) => l => { const m = l.match(/^out_time_(?:us|ms)=(\d+)/); if (m) set(Math.min(1, parseInt(m[1], 10) / 1e6 / Math.max(len, 0.1))); };
const SCALE = 'scale=trunc(iw*min(1\\,' + (SMALL ? 1280 : 1920) + '/max(iw\\,ih))/2)*2:-2';
const SCALE_SM = 'scale=trunc(iw*min(1\\,' + (SMALL ? 854 : 1280) + '/max(iw\\,ih))/2)*2:-2';
const ENC = [...(SMALL ? ['-threads', '2'] : []), '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '20', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-b:a', '160k', '-movflags', '+faststart'];

async function work(j) {
  const d = j.dir, inp = path.join(d, 'in'), cut = ['-ss', String(j.ss), '-t', String(j.dur)];
  const set = base => span => f => { j.progress = Math.round((base + span * f) * 100); };
  if (j.op === 'stabilize') {
    j.out = path.join(d, 'out.mp4');
    if (VIDSTAB) {
      await run('ffmpeg', ['-y', '-hide_banner', '-progress', 'pipe:1', ...cut, '-i', inp, '-vf', SCALE + ',vidstabdetect=shakiness=7:accuracy=12:result=t.trf', '-an', '-f', 'null', '-'], progressOf(j.dur, set(0)(0.45)), d);
      await run('ffmpeg', ['-y', '-hide_banner', '-progress', 'pipe:1', ...cut, '-i', inp, '-vf', SCALE + ',vidstabtransform=input=t.trf:smoothing=25:zoom=3:optzoom=0,unsharp=5:5:0.6:3:3:0.3', ...ENC, j.out], progressOf(j.dur, set(0.45)(0.55)), d);
    } else {
      await run('ffmpeg', ['-y', '-hide_banner', '-progress', 'pipe:1', ...cut, '-i', inp, '-vf', SCALE + ',deshake=rx=48:ry=48,crop=iw*0.94:ih*0.94,' + SCALE, ...ENC, j.out], progressOf(j.dur, set(0)(1)), d);
    }
  } else if (j.op === 'slowmo') {
    const f = j.factor;
    j.out = path.join(d, 'out.mp4');
    const atempo = f === 4 ? 'atempo=0.5,atempo=0.5' : 'atempo=0.5';
    const hasAudio = /audio/.test(has('ffprobe', ['-v', 'error', '-show_entries', 'stream=codec_type', '-of', 'csv=p=0', inp]));
    const args = ['-y', '-hide_banner', '-progress', 'pipe:1', ...cut, '-i', inp,
      '-vf', SCALE_SM + ',setpts=' + f + '*PTS,minterpolate=fps=30:mi_mode=mci:mc_mode=aobmc:me_mode=bidir:vsbmc=1'];
    if (hasAudio) args.push('-af', atempo); else args.push('-an');
    await run('ffmpeg', [...args, ...ENC, j.out], progressOf(j.dur * f, set(0)(1)), d);
  } else {                                                                    // vocals / novocals (demucs)
    const wav = path.join(d, 'in.wav');
    await run('ffmpeg', ['-y', '-hide_banner', ...cut, '-i', inp, '-vn', '-ac', '2', '-ar', '44100', wav], null, d);
    j.progress = 5;
    await run(path.join(HOME, 'venv', 'bin', 'demucs'), ['-n', 'htdemucs', '--two-stems=vocals', '-j', '2', '-o', path.join(d, 'sep'), wav],
      l => { const m = l.match(/(\d{1,3})%\|/); if (m) j.progress = 5 + Math.round(parseInt(m[1], 10) * 0.9); }, d);
    const stem = path.join(d, 'sep', 'htdemucs', 'in', j.op === 'vocals' ? 'vocals.wav' : 'no_vocals.wav');
    j.out = path.join(d, 'out.m4a');
    await run('ffmpeg', ['-y', '-hide_banner', '-i', stem, '-c:a', 'aac', '-b:a', '192k', j.out], null, d);
  }
  fs.rmSync(inp, { force: true });
}

async function next() {
  if (busy || !queue.length) return;
  busy = true;
  const j = queue.shift();
  j.state = 'running'; j.progress = 0; j.started = Date.now();
  log('start', j.id, j.op, j.dur + 's');
  try { await work(j); j.state = 'done'; j.progress = 100; log('done', j.id, Math.round((Date.now() - j.started) / 1000) + 's'); }
  catch (e) { j.state = 'error'; j.error = String(e.message || e).slice(0, 300); log('error', j.id, j.error); }
  busy = false;
  next();
}

// old jobs are removed after 2 hours (also left-over folders from before a restart)
setInterval(() => {
  for (const [id, j] of jobs) if (Date.now() - j.created > 2 * 3600e3 && j.state !== 'running') { fs.rmSync(j.dir, { recursive: true, force: true }); jobs.delete(id); }
  for (const n of fs.readdirSync(JOBS)) if (!jobs.has(n)) fs.rmSync(path.join(JOBS, n), { recursive: true, force: true });
}, 10 * 60e3);
for (const n of fs.readdirSync(JOBS)) fs.rmSync(path.join(JOBS, n), { recursive: true, force: true });

const send = (res, code, obj) => { res.writeHead(code, { 'Content-Type': 'application/json', 'Access-Control-Allow-Origin': '*' }); res.end(JSON.stringify(obj)); };

http.createServer(async (req, res) => {
  try {
    const u = new URL(req.url, 'http://x');
    const p = u.pathname.replace(/\/+$/, '');
    if (req.method === 'OPTIONS') { res.writeHead(204, { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'Authorization, Content-Type' }); return res.end(); }
    if (p === '/ai/health') return send(res, 200, { ok: true, ops: OPS, vidstab: VIDSTAB, small: SMALL, limits: LIMITS, queue: queue.length + (busy ? 1 : 0) });

    if (req.method === 'POST' && p === '/ai/jobs') {
      const uid = await uidOf(req);
      if (!uid) { req.resume(); return send(res, 401, { error: 'Please log in' }); }
      const op = u.searchParams.get('op');
      if (!OPS.includes(op)) { req.resume(); return send(res, 400, { error: op === 'vocals' || op === 'novocals' ? 'Voice tools are not installed on the server yet' : 'Unknown tool' }); }
      for (const j of jobs.values()) if (j.uid === uid && (j.state === 'queued' || j.state === 'running')) { req.resume(); return send(res, 429, { error: 'Your last job is still working. Please wait.' }); }
      if (queue.length >= 6) { req.resume(); return send(res, 503, { error: 'The server is busy. Please try again in a few minutes.' }); }
      const len = parseInt(req.headers['content-length'] || '0', 10);
      if (len > MAX_UPLOAD) { req.resume(); return send(res, 413, { error: 'The file is too big' }); }
      const id = crypto.randomBytes(9).toString('hex');
      const dir = path.join(JOBS, id);
      fs.mkdirSync(dir, { recursive: true });
      const inp = path.join(dir, 'in');
      let got = 0, tooBig = false;
      await new Promise((resolve, reject) => {
        const w = fs.createWriteStream(inp);
        req.on('data', c => { got += c.length; if (got > MAX_UPLOAD && !tooBig) { tooBig = true; req.unpipe(w); w.end(); req.resume(); } });
        req.pipe(w);
        w.on('finish', resolve); w.on('error', reject); req.on('error', reject);
      });
      if (tooBig) { fs.rmSync(dir, { recursive: true, force: true }); return send(res, 413, { error: 'The file is too big' }); }
      const full = probe(inp);
      if (!full) { fs.rmSync(dir, { recursive: true, force: true }); return send(res, 400, { error: 'The file could not be read' }); }
      const ss = Math.max(0, Math.min(parseFloat(u.searchParams.get('ss')) || 0, full - 0.1));
      let dur = parseFloat(u.searchParams.get('dur')) || (full - ss);
      dur = Math.max(0.3, Math.min(dur, full - ss));
      if (dur > LIMITS[op] + 0.5) { fs.rmSync(dir, { recursive: true, force: true }); return send(res, 400, { error: 'Too long: max ' + LIMITS[op] + ' seconds for this tool. Split or trim first.' }); }
      const factor = u.searchParams.get('factor') === '4' ? 4 : 2;
      const j = { id, uid, op, ss, dur, factor, dir, state: 'queued', progress: 0, created: Date.now() };
      jobs.set(id, j); queue.push(j);
      log('new', id, op, 'uid', uid.slice(0, 6), (got / 1048576).toFixed(1) + ' MB');
      next();
      return send(res, 200, { id });
    }

    const m = p.match(/^\/ai\/jobs\/([a-f0-9]{18})(\/result)?$/);
    if (m && req.method === 'GET') {
      const j = jobs.get(m[1]);
      if (!j) return send(res, 404, { error: 'Job not found (it may have expired)' });
      const uid = await uidOf(req);
      if (uid !== j.uid) return send(res, 401, { error: 'Please log in' });
      if (!m[2]) return send(res, 200, { state: j.state, progress: j.progress, error: j.error || null, ahead: j.state === 'queued' ? queue.indexOf(j) + (busy ? 1 : 0) : 0 });
      if (j.state !== 'done') return send(res, 409, { error: 'Not ready' });
      const st = fs.statSync(j.out);
      res.writeHead(200, { 'Content-Type': j.out.endsWith('.m4a') ? 'audio/mp4' : 'video/mp4', 'Content-Length': st.size });
      fs.createReadStream(j.out).pipe(res);
      return;
    }
    send(res, 404, { error: 'Not found' });
  } catch (e) {
    log('fail', e.message);
    try { send(res, 500, { error: 'Server error' }); } catch (x) {}
  }
}).listen(PORT, '127.0.0.1', () => log('ClipVerse AI tools on 127.0.0.1:' + PORT, 'ops', OPS.join(','), 'vidstab', VIDSTAB));
