import { addEvent, events, validVersion, STATUSES } from '../lib/events.js';

// Carries the latest result of each feature from one version into another. Every copied result is a normal history entry.
export default async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  if (req.method !== 'POST') { res.setHeader('Allow', 'POST'); return res.status(405).json({ error: 'Method not allowed' }); }
  try {
    const body = typeof req.body === 'string' ? JSON.parse(req.body || '{}') : (req.body ?? {});
    const code = process.env.TESTER_CODE;
    if (code && body.code !== code) return res.status(403).json({ error: 'Wrong tester code' });
    const { from, to } = body;
    if (!validVersion(from) || !validVersion(to)) return res.status(400).json({ error: 'Pick both versions' });
    if (from === to) return res.status(400).json({ error: 'Pick a different version to copy from' });
    const tester = String(body.tester ?? '').trim().slice(0, 40);
    if (!tester) return res.status(400).json({ error: 'Enter your name first' });
    const include = new Set((Array.isArray(body.statuses) ? body.statuses : ['pass', 'fail', 'blocked']).filter((s) => STATUSES.includes(s) && s !== 'untested'));
    const overwrite = body.overwrite === true;

    const latest = (list) => { const m = new Map(); for (const e of list) m.set(e.feature, e); return m; };
    const [src, dst] = await Promise.all([events(from), events(to)]);
    const already = latest(dst);
    const todo = [...latest(src).values()].filter((e) => include.has(e.status) && (overwrite || !already.has(e.feature) || already.get(e.feature).status === 'untested'));

    const copied = [];
    for (let i = 0; i < todo.length; i += 10) {
      const batch = await Promise.all(todo.slice(i, i + 10).map((e) => addEvent({
        version: to, feature: e.feature, status: e.status, tester,
        note: `Carried over from ${from} (${e.tester}${e.note ? ': ' + e.note : ''})`,
      })));
      copied.push(...batch);
    }
    return res.status(200).json({ copied: copied.length, skipped: latest(src).size - copied.length, events: copied });
  } catch (e) {
    return res.status(400).json({ error: e.message || 'Error' });
  }
}
