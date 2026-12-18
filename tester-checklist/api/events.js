import { addEvent, events, validVersion } from '../lib/events.js';

export default async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  try {
    if (req.method === 'GET') {
      const v = String(req.query.version ?? '');
      if (!validVersion(v)) return res.status(400).json({ error: 'Bad version' });
      return res.status(200).json({ events: await events(v) });
    }
    if (req.method === 'POST') {
      const code = process.env.TESTER_CODE;
      const body = typeof req.body === 'string' ? JSON.parse(req.body || '{}') : (req.body ?? {});
      if (code && body.code !== code) return res.status(403).json({ error: 'Wrong tester code' });
      return res.status(200).json({ event: await addEvent(body) });
    }
    res.setHeader('Allow', 'GET, POST');
    return res.status(405).json({ error: 'Method not allowed' });
  } catch (e) {
    return res.status(400).json({ error: e.message || 'Error' });
  }
}
