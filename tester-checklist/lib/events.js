import { list, put } from '@vercel/blob';

// Every change is its own blob, never overwritten, so the history is complete and two testers can't clobber each other.
// All of an event's data is in its pathname, so one list() call returns the whole history without reading any blob.
export const STATUSES = ['untested', 'pass', 'fail', 'blocked'];
const VERSION = /^[0-9A-Za-z.\-]{1,40}$/;
const FEATURE = /^[a-z0-9\-]{1,60}$/;

const b64 = (s) => Buffer.from(s, 'utf8').toString('base64url');
const unb64 = (s) => Buffer.from(s, 'base64url').toString('utf8');

export function validVersion(v) { return typeof v === 'string' && VERSION.test(v); }

export async function addEvent({ version, feature, status, tester, note }) {
  if (!validVersion(version)) throw new Error('Bad version');
  if (typeof feature !== 'string' || !FEATURE.test(feature)) throw new Error('Bad feature');
  if (!STATUSES.includes(status)) throw new Error('Bad status');
  tester = String(tester ?? '').trim().slice(0, 40);
  note = String(note ?? '').trim().slice(0, 280);
  if (!tester) throw new Error('Enter your name first');
  const at = Date.now();
  const rand = Math.random().toString(36).slice(2, 8);
  const meta = b64(JSON.stringify({ t: tester, n: note }));
  const pathname = `events/${version}/${String(at).padStart(14, '0')}~${rand}~${feature}~${status}~${meta}.json`;
  await put(pathname, '{}', { access: 'private', addRandomSuffix: false, contentType: 'application/json' });
  return { at, version, feature, status, tester, note };
}

export async function events(version) {
  const out = [];
  let cursor;
  do {
    const r = await list({ prefix: `events/${version}/`, cursor, limit: 1000 });
    for (const b of r.blobs) {
      const name = b.pathname.slice(`events/${version}/`.length).replace(/\.json$/, '');
      const [at, , feature, status, meta] = name.split('~');
      try { const m = JSON.parse(unb64(meta)); out.push({ at: Number(at), feature, status, tester: m.t, note: m.n }); } catch { /* skip malformed */ }
    }
    cursor = r.hasMore ? r.cursor : undefined;
  } while (cursor);
  return out.sort((a, b) => a.at - b.at);
}

export async function versions() {
  const r = await list({ prefix: 'events/', mode: 'folded' });
  return (r.folders ?? []).map((f) => f.replace(/^events\//, '').replace(/\/$/, '')).filter(validVersion);
}
