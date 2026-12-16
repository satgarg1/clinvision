// ClinVision service worker: only for the patient's queue page.
//
// After a patient has opened their queue link once, this keeps the page and the files it needs on the phone, so
// the link still opens with no internet (the page then shows the last place it knew, marked with the time).
// Nothing else on the site is touched: every other request goes straight to the network as if this file did
// not exist, and the data itself (the queue status) is never stored here, the page keeps its own copy.

const CACHE = 'clinvision-queue-v1';
const MAX_ENTRIES = 80;

function isCacheableAsset(url) {
  return url.origin === self.location.origin
    ? /\.(js|css|png|webp|jpg|svg|woff2?)$/i.test(url.pathname)
    : /^(cdn\.jsdelivr\.net|fonts\.googleapis\.com|fonts\.gstatic\.com)$/.test(url.hostname);
}

function isQueuePath(pathname) {
  return pathname === '/queue.html' || /^\/q\/[A-Za-z0-9]{6,24}\/?$/.test(pathname);
}

self.addEventListener('install', (event) => {
  event.waitUntil((async () => {
    const cache = await caches.open(CACHE);
    // /404.html is what the short link /q/CODE loads (it forwards to the queue page), so both are kept.
    for (const path of ['/queue.html', '/404.html']) {
      try { await cache.put(path, await fetch(path, { cache: 'reload' })); } catch (e) { /* offline during install */ }
    }
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', (event) => {
  event.waitUntil((async () => {
    const keys = await caches.keys();
    await Promise.all(keys.filter((key) => key !== CACHE).map((key) => caches.delete(key)));
    await self.clients.claim();
  })());
});

async function trim(cache) {
  const keys = await cache.keys();
  const extra = keys.length - MAX_ENTRIES;
  for (let i = 0; i < extra; i++) await cache.delete(keys[i]);
}

// The page itself: always the newest copy when there is a connection, the saved copy when there is not.
async function pageNetworkFirst(request, url) {
  const cache = await caches.open(CACHE);
  const key = url.pathname === '/queue.html' ? '/queue.html' : '/404.html';
  try {
    const response = await fetch(request);
    if (response && response.status === 200 && url.pathname === '/queue.html') {
      cache.put(key, response.clone());
    }
    return response;
  } catch (e) {
    const saved = await cache.match(key);
    if (saved) return saved;
    throw e;
  }
}

// Scripts, styles, pictures and fonts of the queue page: the saved copy at once, refreshed in the background.
// Files carry a version in their address, so a new version is a different entry.
async function assetStaleWhileRevalidate(request) {
  const cache = await caches.open(CACHE);
  const saved = await cache.match(request);
  const refresh = fetch(request).then((response) => {
    if (response && (response.ok || response.type === 'opaque')) {
      cache.put(request, response.clone()).then(() => trim(cache)).catch(() => { });
    }
    return response;
  }).catch(() => null);
  return saved || (await refresh) || Response.error();
}

self.addEventListener('fetch', (event) => {
  const request = event.request;
  if (request.method !== 'GET') return;
  const url = new URL(request.url);
  const sameOrigin = url.origin === self.location.origin;

  if (request.mode === 'navigate') {
    if (sameOrigin && isQueuePath(url.pathname)) event.respondWith(pageNetworkFirst(request, url));
    return;
  }

  // Files are kept only when they are asked for by the queue page, so the staff pages are never served old files.
  let fromQueuePage = false;
  try { fromQueuePage = !!request.referrer && isQueuePath(new URL(request.referrer).pathname); } catch (e) { /* no referrer */ }
  if (!fromQueuePage) return;

  if (isCacheableAsset(url)) event.respondWith(assetStaleWhileRevalidate(request));
});

// The page reports the files it loaded the first time (the worker is not in charge yet while they load), so the
// very first visit is already enough for the page to open offline next time.
self.addEventListener('message', (event) => {
  const message = event.data;
  if (!message || message.type !== 'cache-urls' || !Array.isArray(message.urls)) return;
  event.waitUntil((async () => {
    const cache = await caches.open(CACHE);
    for (const href of message.urls.slice(0, 40)) {
      try {
        const url = new URL(href, self.location.origin);
        if (!isCacheableAsset(url) || await cache.match(url.href)) continue;
        const response = await fetch(url.href, { mode: url.origin === self.location.origin ? 'same-origin' : 'no-cors' });
        if (response && (response.ok || response.type === 'opaque')) await cache.put(url.href, response);
      } catch (e) { /* skip this file */ }
    }
    await trim(cache);
  })());
});
