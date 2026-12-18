import { act, ideas } from '../lib/ideas.js';

export default async function handler(req, res) {
  res.setHeader('Cache-Control', 'no-store');
  try {
    if (req.method === 'GET') return res.status(200).json({ ideas: await ideas() });
    if (req.method === 'POST') {
      const body = typeof req.body === 'string' ? JSON.parse(req.body || '{}') : (req.body ?? {});
      const code = process.env.TESTER_CODE;
      if (code && body.code !== code) return res.status(403).json({ error: 'Wrong tester code' });
      return res.status(200).json(await act(body));
    }
    res.setHeader('Allow', 'GET, POST');
    return res.status(405).json({ error: 'Method not allowed' });
  } catch (e) {
    return res.status(400).json({ error: e.message || 'Error' });
  }
}
