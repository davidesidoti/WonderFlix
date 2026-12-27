// Prova offline: scarica i segmenti e li scrive nello spazio privato del sito
// (OPFS). `done.log` ha una riga per file finito: si riparte da lì.
const CONCURRENCY = 2;
const ATTEMPTS = 10;
let stopped = false;
let running = false;

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function write(dir, name, bytes) {
  const handle = await dir.getFileHandle(name, { create: true });
  const access = await handle.createSyncAccessHandle();
  try {
    access.truncate(0);
    const written = access.write(bytes, { at: 0 });
    if (written !== bytes.byteLength) throw new Error(`short write ${written}/${bytes.byteLength}`);
    access.flush();
  } finally {
    access.close();
  }
}

async function fetchBytes(url, headers) {
  let last;
  for (let attempt = 0; attempt < ATTEMPTS && !stopped; attempt++) {
    if (attempt > 0) {
      postMessage({ type: 'retry', attempt, error: String(last) });
      await sleep(Math.min(1000 * 2 ** (attempt - 1), 15000));
    }
    const abort = new AbortController();
    const timer = setTimeout(() => abort.abort(), 120000);
    try {
      const response = await fetch(url, { headers, signal: abort.signal, cache: 'no-store' });
      if (response.status === 401 || response.status === 403) {
        throw Object.assign(new Error('HTTP ' + response.status), { fatal: true });
      }
      if (!response.ok) throw new Error('HTTP ' + response.status);
      const bytes = new Uint8Array(await response.arrayBuffer());
      if (bytes.byteLength === 0) throw new Error('empty segment');
      return bytes;
    } catch (error) {
      if (error.fatal) throw error;
      last = error;
    } finally {
      clearTimeout(timer);
    }
  }
  throw last || new Error('stopped');
}

async function run({ id, files, headers }) {
  const root = await navigator.storage.getDirectory();
  const dir = await (await root.getDirectoryHandle('wf-offline-test', { create: true }))
    .getDirectoryHandle(id, { create: true });
  const log = await (await dir.getFileHandle('done.log', { create: true })).createSyncAccessHandle();
  try {
    const existing = new Uint8Array(log.getSize());
    log.read(existing, { at: 0 });
    const text = new TextDecoder().decode(existing);
    // Una riga a metà (app chiusa mentre scriveva) non vale.
    const complete = text.slice(0, text.lastIndexOf('\n') + 1);
    let offset = new TextEncoder().encode(complete).byteLength;
    log.truncate(offset);
    const done = new Map(complete.split('\n').filter(Boolean).map((line) => {
      const [name, size] = line.split(' ');
      return [name, Number(size)];
    }));
    let bytes = [...done.values()].reduce((sum, size) => sum + size, 0);
    const pending = files.filter((file) => !done.has(file.name));
    postMessage({ type: 'progress', done: done.size, total: files.length, bytes, added: 0 });
    let next = 0;
    let failure = null;
    const lane = async () => {
      while (!stopped && !failure && next < pending.length) {
        const file = pending[next++];
        try {
          const data = await fetchBytes(file.url, headers);
          await write(dir, file.name, data);
          const line = new TextEncoder().encode(`${file.name} ${data.byteLength}\n`);
          log.write(line, { at: offset });
          offset += line.byteLength;
          log.flush();
          done.set(file.name, data.byteLength);
          bytes += data.byteLength;
          postMessage({ type: 'progress', done: done.size, total: files.length, bytes, added: data.byteLength });
        } catch (error) {
          failure = failure || error;
        }
      }
    };
    await Promise.all(Array.from({ length: CONCURRENCY }, lane));
    if (stopped) postMessage({ type: 'paused' });
    else if (failure) postMessage({ type: 'failed', error: `${failure.name}: ${failure.message}` });
    else postMessage({ type: 'done', bytes });
  } finally {
    log.close();
  }
}

self.onmessage = async ({ data }) => {
  if (data.type === 'stop') {
    stopped = true;
    return;
  }
  if (running) return;
  running = true;
  stopped = false;
  try {
    await run(data);
  } catch (error) {
    postMessage({ type: 'failed', error: `${error.name}: ${error.message}` });
  } finally {
    running = false;
  }
};
