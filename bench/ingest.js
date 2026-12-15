// k6 load for POST /api/event: a pool of visitors (IP + user agent) browsing
// random pages, so sessions are both created and extended.
import http from 'k6/http';

const BASE = __ENV.BASE;
const DOMAIN = __ENV.DOMAIN;

export const options = {
  vus: Number(__ENV.VUS || 32),
  duration: `${__ENV.SECS || 60}s`,
  discardResponseBodies: true,
};

const UAS = [
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Safari/605.1.15',
  'Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1',
  'Mozilla/5.0 (X11; Linux x86_64; rv:133.0) Gecko/20100101 Firefox/133.0',
  'Mozilla/5.0 (Linux; Android 15; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
];
const REFS = ['', '', 'https://www.google.com/', 'https://news.ycombinator.com/', 'https://twitter.com/'];

export default function () {
  const v = Math.floor(Math.random() * 20000);
  const ip = `${11 + (v % 180)}.${(v >> 3) % 250}.${(v >> 5) % 250}.${1 + (v % 250)}`;
  const path = `/k6/${Math.floor(Math.pow(Math.random(), 2) * 300)}`;
  const body = JSON.stringify({
    n: 'pageview',
    u: `https://${DOMAIN}${path}`,
    d: DOMAIN,
    r: REFS[v % REFS.length],
  });
  http.post(`${BASE}/api/event`, body, {
    headers: {
      'Content-Type': 'application/json',
      'User-Agent': UAS[v % UAS.length],
      'X-Forwarded-For': ip,
    },
  });
}
