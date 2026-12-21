const ENDPOINT = '/_beacon';
const UTM_KEYS = ['utm_source', 'utm_medium', 'utm_campaign'];

const viewGroupId = crypto.getRandomValues(new Uint16Array(1))[0] || 1;

let lastPath = null;
let isInitialLoad = true;

function getViewportWidth() {
  const w = Math.floor(window.innerWidth / 100) * 100;
  return Math.max(300, Math.min(2000, w));
}

function getSafeExternalReferrer() {
  if (!isInitialLoad || !document.referrer) return '';
  try {
    const url = new URL(document.referrer);
    if (url.origin === location.origin) return '';
    return (url.origin + url.pathname).slice(0, 256);
  } catch {
    return '';
  }
}

export function trackPageView(path = location.pathname) {
  if (!navigator.sendBeacon) return;

  const cleanPath = String(path).split('?')[0].slice(0, 256);
  if (cleanPath === lastPath) return;

  const params = new URLSearchParams();
  params.set('p', cleanPath);
  params.set('g', String(viewGroupId));
  params.set('nav', isInitialLoad ? 'init' : 'spa');
  params.set('vp', String(getViewportWidth()));

  const lang = (navigator.language || '').split('-')[0].toLowerCase();
  if (lang) params.set('l', lang.slice(0, 8));

  if (isInitialLoad) {
    const ref = getSafeExternalReferrer();
    if (ref) params.set('r', ref);

    const search = new URLSearchParams(location.search);
    for (const key of UTM_KEYS) {
      const val = search.get(key);
      if (val) params.set(key, val.slice(0, 64));
    }
  }

  lastPath = cleanPath;
  isInitialLoad = false;

  navigator.sendBeacon(`${ENDPOINT}?${params.toString()}`);
}
