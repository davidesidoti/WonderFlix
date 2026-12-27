// Prova offline: tiene in cache i file della pagina (avvio senza rete) e serve
// i segmenti salvati sotto media/<id>/ al player HLS di Safari.
const VERSION = 'v1';
const SHELL = ['./index.html', './app.js?v=1', './worker.js?v=1', './hls.min.js', './manifest.json'];

self.addEventListener('install', (event) => {
  event.waitUntil((async () => {
    const cache = await caches.open('wf-offline-test-' + VERSION);
    await cache.addAll(SHELL.map((url) => new Request(url, { cache: 'reload' })));
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', (event) => {
  event.waitUntil((async () => {
    // Stessa origine del sito vero: si toccano solo le cache di questa prova.
    for (const key of await caches.keys()) {
      if (key.startsWith('wf-offline-test-') && key !== 'wf-offline-test-' + VERSION) await caches.delete(key);
    }
    await self.clients.claim();
  })());
});

const isolation = {
  'Cross-Origin-Opener-Policy': 'same-origin',
  'Cross-Origin-Embedder-Policy': 'require-corp',
  'Cross-Origin-Resource-Policy': 'same-origin',
};

async function media(request, id, name) {
  try {
    const root = await navigator.storage.getDirectory();
    const dir = await (await root.getDirectoryHandle('wf-offline-test')).getDirectoryHandle(id);
    const file = await (await dir.getFileHandle(name)).getFile();
    const type = name.endsWith('.m3u8') ? 'application/vnd.apple.mpegurl' : 'video/mp4';
    const headers = { 'Content-Type': type, 'Accept-Ranges': 'bytes', ...isolation };
    const range = /^bytes=(\d+)-(\d*)$/.exec(request.headers.get('Range') || '');
    if (!range) return new Response(file, { headers: { ...headers, 'Content-Length': String(file.size) } });
    const start = Number(range[1]);
    const end = Math.min(range[2] ? Number(range[2]) : file.size - 1, file.size - 1);
    if (start > end) {
      return new Response(null, { status: 416, headers: { 'Content-Range': `bytes */${file.size}` } });
    }
    return new Response(file.slice(start, end + 1), {
      status: 206,
      headers: {
        ...headers,
        'Content-Range': `bytes ${start}-${end}/${file.size}`,
        'Content-Length': String(end - start + 1),
      },
    });
  } catch (error) {
    return new Response(String(error), { status: 404 });
  }
}

self.addEventListener('fetch', (event) => {
  const url = new URL(event.request.url);
  const scope = new URL(self.registration.scope);
  if (event.request.method !== 'GET' || url.origin !== scope.origin || !url.pathname.startsWith(scope.pathname)) return;
  const path = url.pathname.slice(scope.pathname.length);
  const match = /^media\/([^/]+)\/([^/]+)$/.exec(path);
  if (match) {
    event.respondWith(media(event.request, match[1], match[2]));
    return;
  }
  event.respondWith((async () => {
    const cache = await caches.open('wf-offline-test-' + VERSION);
    const key = path === '' ? './index.html' : event.request;
    return (await cache.match(key)) || fetch(event.request);
  })());
});
