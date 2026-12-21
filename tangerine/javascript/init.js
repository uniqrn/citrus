import { trackPageView } from './beacon.js';

function sendInitial() {
  trackPageView();
}

if (document.prerendering) {
  document.addEventListener('prerenderingchange', sendInitial, { once: true });
} else {
  sendInitial();
}
