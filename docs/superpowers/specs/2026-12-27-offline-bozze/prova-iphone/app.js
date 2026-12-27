// Prova offline per iPhone: accesso con Quick Connect, scaricamento di un
// titolo rimpacchettato in HLS fMP4 (video copiato) e riproduzione senza rete.
'use strict';

const params = new URLSearchParams(location.search);
const SERVER = location.origin + (params.get('server') || '/jellyfin');
const STORE = 'wf-offline-test';
const $ = (id) => document.getElementById(id);
const gb = (bytes) => (bytes / 1e9).toFixed(2) + ' GB';
const video = $('video');

// ---------------------------------------------------------------- registro

const lines = JSON.parse(localStorage.getItem(STORE + '.log') || '[]');
function log(message) {
  lines.push(new Date().toISOString().slice(5, 19).replace('T', ' ') + ' ' + message);
  while (lines.length > 400) lines.shift();
  localStorage.setItem(STORE + '.log', JSON.stringify(lines));
  $('log').textContent = lines.join('\n');
  $('log').scrollTop = $('log').scrollHeight;
}
window.addEventListener('error', (event) => log('page error: ' + event.message));
window.addEventListener('unhandledrejection', (event) => log('page error: ' + event.reason));

// ---------------------------------------------------------------- Jellyfin

const session = JSON.parse(localStorage.getItem(STORE + '.session') || 'null') || {};
session.deviceId = session.deviceId || Array.from(crypto.getRandomValues(new Uint8Array(16)), (b) => b.toString(16).padStart(2, '0')).join('');
const saveSession = () => localStorage.setItem(STORE + '.session', JSON.stringify(session));
saveSession();

function authorization() {
  const parts = ['Client="WonderFlix offline test"', 'Device="Offline test"', `DeviceId="${session.deviceId}"`, 'Version="1"'];
  if (session.token) parts.push(`Token="${session.token}"`);
  return 'MediaBrowser ' + parts.join(', ');
}

async function api(path, { method = 'GET', body } = {}) {
  const response = await fetch(SERVER + path, {
    method,
    headers: { Authorization: authorization(), ...(body ? { 'Content-Type': 'application/json' } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  if (response.status === 401 && session.token) {
    delete session.token;
    saveSession();
    log('signed out by the server');
    showLogin();
  }
  if (!response.ok) throw new Error(`${method} ${path.split('?')[0]}: HTTP ${response.status}`);
  const text = await response.text();
  return text ? JSON.parse(text) : null;
}

let loginRun = 0;
async function showLogin() {
  const run = ++loginRun;
  $('login').hidden = false;
  $('picker').hidden = true;
  $('signout').hidden = true;
  while (run === loginRun && !session.token) {
    try {
      const request = await api('/QuickConnect/Initiate', { method: 'POST' });
      $('code').textContent = request.Code;
      $('login-status').textContent = 'Waiting for you to confirm it…';
      const expires = Date.now() + 9 * 60 * 1000;
      while (run === loginRun && Date.now() < expires) {
        await new Promise((resolve) => setTimeout(resolve, 3000));
        const state = await api('/QuickConnect/Connect?secret=' + encodeURIComponent(request.Secret));
        if (!state.Authenticated) continue;
        const result = await api('/Users/AuthenticateWithQuickConnect', { method: 'POST', body: { Secret: request.Secret } });
        session.token = result.AccessToken;
        session.userId = result.User.Id;
        saveSession();
        log('signed in');
        break;
      }
    } catch (error) {
      $('login-status').textContent = 'Trying again: ' + error.message;
      await new Promise((resolve) => setTimeout(resolve, 4000));
    }
  }
  if (run === loginRun) signedIn();
}

function signedIn() {
  $('login').hidden = true;
  $('picker').hidden = !!saved;
  $('signout').hidden = false;
  if (!saved) search('');
}

$('signout').onclick = async () => {
  await api('/Sessions/Logout', { method: 'POST' }).catch(() => {});
  delete session.token;
  saveSession();
  showLogin();
};

let searchRun = 0;
let searchTimer;
$('search').oninput = () => {
  clearTimeout(searchTimer);
  searchTimer = setTimeout(() => search($('search').value.trim()), 350);
};

async function search(term) {
  const run = ++searchRun;
  const query = new URLSearchParams({
    userId: session.userId, includeItemTypes: 'Movie,Episode', recursive: 'true', limit: '20',
    fields: 'MediaSources', sortBy: 'DateCreated', sortOrder: 'Descending', isMissing: 'false',
  });
  if (term) query.set('searchTerm', term);
  let page;
  try {
    page = await api('/Items?' + query);
  } catch (error) {
    $('results').textContent = error.message;
    return;
  }
  if (run !== searchRun) return;
  $('results').replaceChildren(...page.Items.map((item) => {
    const source = (item.MediaSources || [])[0] || {};
    const streams = source.MediaStreams || [];
    const picture = streams.find((s) => s.Type === 'Video') || {};
    const sound = streams.find((s) => s.Type === 'Audio') || {};
    const name = item.SeriesName
      ? `${item.SeriesName} ${item.ParentIndexNumber}x${item.IndexNumber} ${item.Name}` : item.Name;
    const details = `${gb(source.Size || 0)} · ${source.Container} · ${picture.Codec} ${picture.Height}p · ${sound.Codec}`;
    const button = document.createElement('button');
    button.className = 'item';
    button.append(name, document.createElement('br'));
    const small = document.createElement('span');
    small.className = 'muted';
    small.textContent = details;
    button.append(small);
    button.onclick = () => choose(item, name, details, source.Size || 0).catch((error) => {
      log('could not prepare: ' + error.message);
      alert('Could not prepare this title: ' + error.message);
    });
    return button;
  }));
}

// ---------------------------------------------------------------- file locali

async function itemDir(id, create) {
  const root = await navigator.storage.getDirectory();
  return (await root.getDirectoryHandle(STORE, { create })).getDirectoryHandle(id, { create });
}
async function readLocal(id, name) {
  return (await (await itemDir(id, false)).getFileHandle(name)).getFile();
}

/** Titolo salvato: { id, name, details, size, duration, count, done, bytes, ... } */
let saved = JSON.parse(localStorage.getItem(STORE + '.saved') || 'null');
const saveSaved = () => localStorage.setItem(STORE + '.saved', JSON.stringify(saved));

/** File e playlist del titolo: gli indirizzi dei segmenti di un film superano
 *  lo spazio del localStorage, quindi stanno in IndexedDB. */
let plan = null;
function planStore(mode, action) {
  return new Promise((resolve, reject) => {
    const open = indexedDB.open(STORE, 1);
    open.onupgradeneeded = () => open.result.createObjectStore('plan');
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const db = open.result;
      const transaction = db.transaction('plan', mode);
      const request = action(transaction.objectStore('plan'));
      transaction.oncomplete = () => { db.close(); resolve(request.result); };
      transaction.onerror = transaction.onabort = () => { db.close(); reject(transaction.error); };
    };
  });
}

const canPlay = (type) => {
  const source = window.ManagedMediaSource || window.MediaSource;
  return !!(source && source.isTypeSupported(type));
};

function deviceProfile() {
  const audio = ['aac', ...(canPlay('audio/mp4; codecs="ac-3"') ? ['ac3'] : []), ...(canPlay('audio/mp4; codecs="ec-3"') ? ['eac3'] : [])];
  const hevc = canPlay('video/mp4; codecs="hvc1.1.6.L120.90"');
  return {
    Name: 'WonderFlix offline test', MaxStreamingBitrate: 200000000, MaxStaticBitrate: 200000000,
    DirectPlayProfiles: [],
    TranscodingProfiles: [{
      Type: 'Video', Container: 'mp4', Protocol: 'hls', Context: 'Streaming',
      VideoCodec: hevc ? 'hevc,h264' : 'h264', AudioCodec: audio.join(','),
      MaxAudioChannels: '6', MinSegments: 1, BreakOnNonKeyFrames: true,
    }],
    ContainerProfiles: [], CodecProfiles: [],
    SubtitleProfiles: ['srt', 'subrip', 'vtt', 'ass', 'ssa', 'pgssub', 'dvdsub'].map((Format) => ({ Format, Method: 'External' })),
  };
}

async function text(url) {
  const response = await fetch(url, { headers: { Authorization: authorization() } });
  if (!response.ok) throw new Error('playlist HTTP ' + response.status);
  return response.text();
}

async function preparePlaylist(id) {
  const info = await api(`/Items/${id}/PlaybackInfo`, {
    method: 'POST',
    body: {
      UserId: session.userId, StartTimeTicks: 0, MaxStreamingBitrate: 200000000, DeviceProfile: deviceProfile(),
      EnableDirectPlay: true, EnableDirectStream: true, EnableTranscoding: true, SubtitleStreamIndex: -1,
    },
  });
  const source = info.MediaSources && info.MediaSources[0];
  if (!source || !source.TranscodingUrl) throw new Error('the server offered no stream ' + (info.ErrorCode || ''));
  const master = new URL(SERVER + source.TranscodingUrl);
  log('reasons: ' + (master.searchParams.get('TranscodeReasons') || 'none'));
  const masterText = await text(master);
  const variants = masterText.split('\n').map((l) => l.trim()).filter((l) => l && !l.startsWith('#'));
  if (variants.length === 0) throw new Error('empty master playlist');
  const copy = variants.find((v) => !/AllowVideoStreamCopy=false/i.test(v)) || variants[0];
  const media = new URL(copy, master);
  log('codecs: ' + ((/CODECS="([^"]+)"/.exec(masterText) || [])[1] || '?'));
  const mediaText = await text(media);
  const files = [];
  let duration = 0;
  let index = 0;
  const local = mediaText.split('\n').map((raw) => {
    const line = raw.trim();
    const map = /^#EXT-X-MAP:URI="([^"]+)"/.exec(line);
    if (map) {
      const name = `init${files.length}.mp4`;
      files.push({ name, url: new URL(map[1], media).href });
      return line.replace(map[1], name);
    }
    const length = /^#EXTINF:([\d.]+)/.exec(line);
    if (length) duration += Number(length[1]);
    if (!line || line.startsWith('#')) return line;
    const name = `s${index++}.mp4`;
    files.push({ name, url: new URL(line, media).href });
    return name;
  }).join('\n');
  if (index === 0) throw new Error('empty media playlist');
  return { files, playlist: local, duration, playSessionId: info.PlaySessionId };
}

async function choose(item, name, details, size) {
  const estimate = await navigator.storage.estimate();
  if (estimate.quota - estimate.usage < size * 1.05) {
    alert(`Not enough space: ${gb(estimate.quota - estimate.usage)} available to this page.`);
    return;
  }
  log(`chosen: ${details}`);
  const prepared = await preparePlaylist(item.Id);
  log(`${prepared.files.length} files, ${Math.round(prepared.duration / 60)} min`);
  const { files, playlist, ...rest } = prepared;
  await planStore('readwrite', (store) => store.put({ files, playlist }, item.Id));
  plan = { files, playlist };
  saved = { id: item.Id, name, details, size, ...rest, count: files.length, complete: false, startedAt: Date.now(), seconds: 0, bytes: 0 };
  saveSaved();
  $('picker').hidden = true;
  showSaved();
  startDownload();
}

// ---------------------------------------------------------------- scaricamento

const worker = new Worker('worker.js?v=1');
let downloading = false;
let lastTick = 0;
let hiddenAt = 0;
let wakeLock = null;

async function keepAwake() {
  if (!downloading || document.visibilityState !== 'visible') return;
  try {
    wakeLock = await navigator.wakeLock.request('screen');
  } catch (error) {
    log('screen lock not prevented: ' + error.message);
  }
}
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'hidden') {
    hiddenAt = Date.now();
  } else {
    if (downloading && hiddenAt) log(`back after ${Math.round((Date.now() - hiddenAt) / 1000)} s in background`);
    hiddenAt = 0;
    keepAwake();
  }
});

function startDownload() {
  if (downloading || !saved || !plan || saved.complete) return;
  downloading = true;
  lastTick = Date.now();
  keepAwake();
  worker.postMessage({ type: 'start', id: saved.id, files: plan.files, headers: { Authorization: authorization() } });
  log('download started');
  showSaved();
}

function endDownload() {
  downloading = false;
  if (wakeLock) wakeLock.release().catch(() => {});
  wakeLock = null;
  saveSaved();
  showSaved();
}

worker.onerror = (event) => { log('worker error: ' + event.message); endDownload(); };
worker.onmessage = async ({ data }) => {
  if (!saved) return;
  if (data.type === 'progress') {
    const now = Date.now();
    if (data.added) saved.seconds += Math.min((now - lastTick) / 1000, 60);
    lastTick = now;
    saved.done = data.done;
    saved.bytes = data.bytes;
    saveProgress();
  } else if (data.type === 'retry') {
    log(`retry ${data.attempt}: ${data.error}`);
  } else if (data.type === 'done') {
    saved.complete = true;
    saved.completedAt = Date.now();
    try {
      await writePlaylist();
      log(`download complete: ${gb(saved.bytes)} at ${speed()}`);
    } catch (error) {
      saved.complete = false;
      log('playlist not saved: ' + error);
    }
    endDownload();
    if (session.token) {
      api(`/Videos/ActiveEncodings?deviceId=${session.deviceId}&playSessionId=${saved.playSessionId}`, { method: 'DELETE' }).catch(() => {});
    }
    reportDevice();
  } else {
    log(data.type === 'paused' ? 'download paused' : 'download failed: ' + data.error);
    endDownload();
  }
};

/** Il player nativo legge la playlist dal service worker, quindi da un file. */
function writePlaylist() {
  return new Promise((resolve, reject) => {
    const source = `self.onmessage = async ({ data }) => {
      try {
        const root = await navigator.storage.getDirectory();
        const dir = await (await root.getDirectoryHandle(data.store)).getDirectoryHandle(data.id);
        const access = await (await dir.getFileHandle('index.m3u8', { create: true })).createSyncAccessHandle();
        access.truncate(0); access.write(new TextEncoder().encode(data.text), { at: 0 }); access.flush(); access.close();
        postMessage('ok');
      } catch (error) { postMessage(String(error)); }
    };`;
    const url = URL.createObjectURL(new Blob([source], { type: 'text/javascript' }));
    const writer = new Worker(url);
    const finish = (error) => { writer.terminate(); URL.revokeObjectURL(url); error ? reject(error) : resolve(); };
    writer.onmessage = ({ data }) => finish(data === 'ok' ? null : new Error(data));
    writer.onerror = (event) => finish(new Error(event.message || 'worker'));
    writer.postMessage({ store: STORE, id: saved.id, text: plan.playlist });
  });
}

const speed = () => saved.seconds > 0 ? (saved.bytes * 8 / 1e6 / saved.seconds).toFixed(0) + ' Mbit/s' : '?';
let lastPaint = 0;
function saveProgress() {
  if (Date.now() - lastPaint < 500) return;
  lastPaint = Date.now();
  saveSaved();
  paintProgress();
}
function paintProgress() {
  const done = saved.done || 0;
  $('bar').value = saved.complete ? 1 : done / saved.count;
  $('status').textContent = saved.complete
    ? `Complete: ${gb(saved.bytes)}, ${speed()}. Saved ${Math.round((Date.now() - saved.completedAt) / 3600000)} hours ago.`
    : `${done} of ${saved.count} parts · ${gb(saved.bytes)} of about ${gb(saved.size)}` + (downloading ? ` · ${speed()} · keep this page open` : ' · paused');
}
function showSaved() {
  $('saved').hidden = !saved;
  if (!saved) return;
  $('title').textContent = saved.name;
  $('info').textContent = saved.details;
  $('resume').hidden = saved.complete || downloading;
  $('resume').textContent = saved.done ? 'Continue' : 'Download';
  $('pause').hidden = !downloading;
  $('remove').disabled = downloading;
  for (const id of ['check', 'play', 'native']) $(id).hidden = !saved.complete;
  video.hidden = !saved.complete;
  paintProgress();
}

$('resume').onclick = () => (session.token ? startDownload() : alert('Sign in first.'));
$('pause').onclick = () => worker.postMessage({ type: 'stop' });
$('remove').onclick = async () => {
  if (!confirm('Delete the downloaded files of this test?')) return;
  stopPlayer();
  try {
    const root = await navigator.storage.getDirectory();
    await (await root.getDirectoryHandle(STORE)).removeEntry(saved.id, { recursive: true });
    log('files deleted');
  } catch (error) {
    if (error.name !== 'NotFoundError') { log('not deleted: ' + error); return; }
  }
  await planStore('readwrite', (store) => store.delete(saved.id)).catch((error) => log('list not deleted: ' + error));
  saved = null;
  plan = null;
  localStorage.removeItem(STORE + '.saved');
  showSaved();
  if (session.token) signedIn();
  reportDevice();
};

// ---------------------------------------------------------------- riproduzione

let hls = null;
function stopPlayer() {
  if (hls) hls.destroy();
  hls = null;
  video.removeAttribute('src');
  video.load();
}

/** Loader di hls.js che legge dai file salvati, mai dalla rete. */
class LocalLoader {
  constructor() {
    this.context = null;
    this.cancelled = false;
    const timing = () => ({ start: 0, first: 0, end: 0 });
    this.stats = {
      aborted: false, loaded: 0, retry: 0, total: 0, chunkCount: 0, bwEstimate: 0,
      loading: timing(), parsing: { start: 0, end: 0 }, buffering: timing(),
    };
  }
  async load(context, config, callbacks) {
    this.context = context;
    const { stats } = this;
    stats.loading.start = performance.now();
    try {
      const name = new URL(context.url).pathname.split('/').pop();
      let data;
      if (name === 'index.m3u8') {
        await Promise.resolve();
        data = plan.playlist;
      } else {
        let blob = await readLocal(saved.id, name);
        if (context.rangeEnd) blob = blob.slice(context.rangeStart || 0, context.rangeEnd);
        data = await blob.arrayBuffer();
      }
      if (this.cancelled) return;
      stats.loading.first = stats.loading.end = performance.now();
      stats.loaded = stats.total = data.byteLength ?? data.length;
      stats.chunkCount = 1;
      callbacks.onSuccess({ url: context.url, data, code: 200 }, stats, context, null);
    } catch (error) {
      if (this.cancelled) return;
      log('local file not read: ' + error);
      callbacks.onError({ code: 404, text: String(error) }, context, null, stats);
    }
  }
  abort() {
    if (this.cancelled) return;
    this.cancelled = true;
    this.stats.aborted = true;
  }
  destroy() { this.cancelled = true; this.context = null; }
}

const mediaUrl = () => new URL(`media/${saved.id}/index.m3u8`, location.href).href;

function openHls() {
  stopPlayer();
  return new Promise((resolve, reject) => {
    if (!window.Hls || !Hls.isSupported()) { reject(new Error('hls.js is not supported here')); return; }
    const timer = setTimeout(() => reject(new Error('open: no video after 20 s')), 20000);
    hls = new Hls({ loader: LocalLoader, startPosition: 0 });
    let recovered = false;
    hls.on(Hls.Events.ERROR, (_, data) => {
      log(`hls.js ${data.fatal ? 'FATAL ' : ''}${data.type}/${data.details}`);
      if (!data.fatal) return;
      if (data.type === 'mediaError' && !recovered) { recovered = true; hls.recoverMediaError(); return; }
      clearTimeout(timer);
      reject(new Error(data.details));
    });
    video.addEventListener('loadeddata', () => { clearTimeout(timer); resolve(); }, { once: true });
    hls.loadSource(mediaUrl());
    hls.attachMedia(video);
  });
}

/** Aspetta che il video avanzi davvero di mezzo secondo oltre [from]. */
function advances(from, timeout) {
  return new Promise((resolve, reject) => {
    const started = performance.now();
    const tick = setInterval(() => {
      const ok = !video.seeking && !video.paused && video.currentTime > from + 0.5;
      if (ok) { clearInterval(tick); resolve(performance.now() - started); }
      else if (performance.now() - started > timeout) {
        clearInterval(tick);
        reject(new Error(`stuck at ${video.currentTime.toFixed(1)} s, ready state ${video.readyState}`));
      }
    }, 50);
  });
}

function setBusy(busy) {
  for (const id of ['check', 'play', 'native', 'remove']) $(id).disabled = busy;
}

const isOffline = async () => {
  try {
    await fetch(SERVER + '/System/Info/Public?x=' + Date.now(), { cache: 'no-store', signal: AbortSignal.timeout(4000) });
    return false;
  } catch (_) {
    return true;
  }
};

$('check').onclick = async () => {
  setBusy(true);
  let failures = 0;
  try {
    log('--- offline check ---');
    // Il tocco dà il permesso all'audio: play() deve partire prima delle attese.
    const opened = openHls();
    video.play().catch(() => {});
    const offline = await isOffline();
    log(offline ? 'server not reachable: truly offline' : 'WARNING: still online, turn on airplane mode');
    let missing = 0;
    for (const file of plan.files) {
      try { if ((await readLocal(saved.id, file.name)).size === 0) missing++; } catch (_) { missing++; }
    }
    log(`files: ${saved.count}, missing: ${missing}`);
    failures += missing;
    await opened;
    log(`opened: ${video.videoWidth}x${video.videoHeight}, ${Math.round(video.duration / 60)} min`);
    await video.play();
    log(`start: ${Math.round(await advances(0, 15000))} ms`);
    for (const part of [0.1, 0.35, 0.6, 0.85, 0.97, 0.5, 0.05]) {
      const target = video.duration * part;
      video.currentTime = target;
      try {
        log(`jump to ${Math.round(part * 100)}%: ${Math.round(await advances(target, 15000))} ms`);
      } catch (error) {
        failures++;
        log(`jump to ${Math.round(part * 100)}% FAILED: ${error.message}`);
      }
    }
    const before = video.currentTime;
    await new Promise((resolve) => setTimeout(resolve, 15000));
    const played = video.currentTime - before;
    if (played < 13) failures++;
    log(`15 s of playback: ${played.toFixed(1)} s shown`);
    log(failures === 0 ? 'RESULT: PASSED' + (offline ? '' : ' (but online)') : `RESULT: ${failures} PROBLEMS`);
  } catch (error) {
    log('RESULT: FAILED: ' + error.message);
  } finally {
    video.pause();
    setBusy(false);
  }
};

$('play').onclick = async () => {
  try {
    const opened = openHls();
    video.play().catch(() => {});
    await opened;
    await video.play();
    log('playing with hls.js');
  } catch (error) { log('not playing: ' + error.message); }
};

$('native').onclick = async () => {
  stopPlayer();
  log("Safari's player: opening");
  video.onerror = () => { if (!hls && video.error) log(`Safari's player: error ${video.error.code} ${video.error.message}`); };
  video.src = mediaUrl();
  try {
    await video.play();
    log(`Safari's player: works, start in ${Math.round(await advances(0, 15000))} ms`);
  } catch (error) { log("Safari's player: " + error.message); }
};

// ---------------------------------------------------------------- avvio

$('copy').onclick = async () => {
  const report = lines.join('\n');
  try {
    await navigator.clipboard.writeText(report);
    $('copy').textContent = 'Copied';
    setTimeout(() => { $('copy').textContent = 'Copy report'; }, 1500);
  } catch (_) {
    if (navigator.share) await navigator.share({ text: report }).catch(() => {});
  }
};

const standalone = matchMedia('(display-mode: standalone)').matches || navigator.standalone === true;

async function reportDevice() {
  const estimate = await navigator.storage.estimate();
  const persisted = await navigator.storage.persisted();
  $('device').textContent = `${standalone ? 'Home Screen app' : 'Browser tab'} · up to ${gb(estimate.quota)} allowed, ${gb(estimate.usage)} used · `
    + (persisted ? 'files are protected' : 'files are NOT protected from automatic deletion');
  return { estimate, persisted };
}

(async () => {
  $('log').textContent = lines.join('\n');
  $('home-hint').hidden = standalone;
  log(`=== start: ${standalone ? 'home screen' : 'browser'}, ${navigator.onLine ? 'online' : 'OFFLINE'} ===`);
  log(navigator.userAgent);
  try {
    await navigator.serviceWorker.register('sw.js', { scope: './' });
    await navigator.serviceWorker.ready;
  } catch (error) { log('service worker: ' + error.message); }
  const granted = await navigator.storage.persist().catch(() => false);
  const { estimate } = await reportDevice();
  log(`storage: quota ${gb(estimate.quota)}, used ${gb(estimate.usage)}, protected: ${granted}`);
  log('playback: ' + (window.ManagedMediaSource ? 'ManagedMediaSource ' : '') + (window.MediaSource ? 'MediaSource ' : '')
    + Object.entries({
      hevc: 'video/mp4; codecs="hvc1.1.6.L120.90"', hevc10: 'video/mp4; codecs="hvc1.2.4.L153.B0"',
      ac3: 'audio/mp4; codecs="ac-3"', eac3: 'audio/mp4; codecs="ec-3"',
    }).filter(([, type]) => canPlay(type)).map(([name]) => name).join(' '));
  if (saved) {
    plan = (await planStore('readonly', (store) => store.get(saved.id)).catch(() => null)) || null;
    if (!plan) log('the list of saved files is GONE');
  }
  if (saved && plan) {
    let present = 0;
    for (const file of plan.files.slice(0, saved.done || 0)) {
      try { await readLocal(saved.id, file.name); present++; } catch (_) { /* contato sotto */ }
    }
    log(`saved title: ${present}/${saved.complete ? saved.count : saved.done || 0} files still here`
      + (saved.complete ? `, ${((Date.now() - saved.completedAt) / 3600000).toFixed(1)} h after download` : ''));
  }
  showSaved();
  if (session.token) signedIn();
  else if (navigator.onLine) showLogin();
})();
