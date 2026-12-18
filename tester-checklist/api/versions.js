import { versions } from '../lib/events.js';

export default async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  try { return res.status(200).json({ versions: await versions() }); }
  catch (e) { return res.status(500).json({ error: e.message }); }
}
