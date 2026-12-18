import { list, put } from '@vercel/blob';

// Ideas are built from small, never-overwritten records, like the checklist: create, vote, unvote, status.
// Everything is in the pathname, so one list() returns all ideas without reading any blob.
export const IDEA_STATUSES = ['new', 'planned', 'in-progress', 'done', 'declined'];
const b64 = (s) => Buffer.from(s, 'utf8').toString('base64url');
const unb64 = (s) => Buffer.from(s, 'base64url').toString('utf8');
const clean = (v, n) => String(v ?? '').replace(/\s+/g, ' ').trim().slice(0, n);

async function record(id, kind, data) {
  const at = Date.now(), rand = Math.random().toString(36).slice(2, 8);
  const path = `ideas/${id}/${String(at).padStart(14, '0')}~${rand}~${kind}~${b64(JSON.stringify(data))}.json`;
  if (path.length > 900) throw new Error('Too long — shorten the description');
  await put(path, '{}', { access: 'private', addRandomSuffix: false, contentType: 'application/json' });
  return at;
}

export async function act(body) {
  const by = clean(body.tester, 40);
  if (!by) throw new Error('Enter your name first');
  if (body.action === 'create') {
    const title = clean(body.title, 80), text = clean(body.text, 300), area = clean(body.area, 40);
    if (title.length < 4) throw new Error('Give the idea a short title');
    const id = Date.now().toString(36) + Math.random().toString(36).slice(2, 6);
    await record(id, 'create', { title, text, area, by });
    await record(id, 'vote', { by });
    return { id };
  }
  const id = String(body.id ?? '');
  if (!/^[a-z0-9]{6,20}$/.test(id)) throw new Error('Unknown idea');
  if (body.action === 'vote' || body.action === 'unvote') { await record(id, body.action, { by }); return { id }; }
  if (body.action === 'status') {
    if (!IDEA_STATUSES.includes(body.status)) throw new Error('Bad status');
    await record(id, 'status', { by, status: body.status, note: clean(body.note, 120) });
    return { id };
  }
  throw new Error('Unknown action');
}

export async function ideas() {
  const recs = [];
  let cursor;
  do {
    const r = await list({ prefix: 'ideas/', cursor, limit: 1000 });
    for (const b of r.blobs) {
      const [, id, rest] = b.pathname.split('/');
      const [at, , kind, meta] = rest.replace(/\.json$/, '').split('~');
      try { recs.push({ id, at: Number(at), kind, ...JSON.parse(unb64(meta)) }); } catch { /* skip malformed */ }
    }
    cursor = r.hasMore ? r.cursor : undefined;
  } while (cursor);
  recs.sort((a, b) => a.at - b.at);
  const map = new Map();
  for (const r of recs) {
    if (r.kind === 'create') { map.set(r.id, { id: r.id, title: r.title, text: r.text, area: r.area, by: r.by, at: r.at, status: 'new', voters: new Set(), history: [] }); continue; }
    const i = map.get(r.id); if (!i) continue;
    if (r.kind === 'vote') i.voters.add(r.by);
    else if (r.kind === 'unvote') i.voters.delete(r.by);
    else if (r.kind === 'status') { i.status = r.status; i.history.push({ at: r.at, by: r.by, status: r.status, note: r.note }); }
  }
  return [...map.values()].map((i) => ({ ...i, voters: [...i.voters], votes: i.voters.size }));
}
