import {requestBudget} from '../_shared/safety.ts';
// ============================================================================
// $MAIGA Arcade Agent: posts the daily tournament recap to Discord.
// Runs as a Supabase Edge Function. Read-only: it only reads names, scores and
// game types. It NEVER reads or posts wallet addresses.
//
// Secrets it needs (Supabase -> Edge Functions -> Secrets):
//   DISCORD_WEBHOOK_URL   the Discord webhook for your results channel
//   AGENT_SECRET          a long random text only you and the daily schedule know
// Supabase fills in SUPABASE_URL and SUPABASE_ANON_KEY by itself.
// ============================================================================

const SITE = 'https://geopolcoins.xyz';
const DISCORD_INVITE = 'https://discord.gg/KFYCT4xVk';
const GAME_NAMES = {
  invaders: 'Takeover', runner: 'Runner', popper: 'Popper', snake: 'Snake',
  match: 'Match', pacman: 'Pac-Maiga', tetris: 'Tetris', flappy: 'Flappy',
};
const MEDALS = ['🥇', '🥈', '🥉', '4.', '5.'];

// Names come from visitors, so treat them as hostile text: cut the length, remove
// control characters and every character Discord could turn into a mention, link or format.
export function cleanName(s) {
  const t = String(s == null ? '' : s)
    .slice(0, 12)
    .replace(/[\u0000-\u001f\u007f\u200b-\u200f\u202a-\u202e\u2066-\u2069]/g, '')
    .replace(/[\\`*_~|>@#:\[\]()<]/g, '')
    .trim();
  return t || 'anon';
}

const num = (n) => Number(n || 0).toLocaleString('en-US');

export function summarize(entries) {
  const totals = new Map();
  let best = null;
  for (const e of entries) {
    const name = String(e.pilot_name == null ? '' : e.pilot_name);
    const score = Number(e.score) || 0;
    totals.set(name, (totals.get(name) || 0) + score);
    if (!best || score > best.score) best = { name, score, game: e.game_type };
  }
  const ranked = [...totals.entries()]
    .map(([name, total]) => ({ name, total }))
    .sort((a, b) => b.total - a.total || a.name.localeCompare(b.name));
  return { ranked, players: totals.size, runs: entries.length, best };
}

export function buildMessage(tournament, entries) {
  const live = !tournament || tournament.status === 'active';
  const { ranked, players, runs, best } = summarize(entries);
  const dateLabel = tournament && tournament.start_date ? String(tournament.start_date).slice(0, 10) : 'today';

  if (!runs) {
    return {
      username: 'MAIGA Arcade Agent',
      allowed_mentions: { parse: [] },
      embeds: [{
        title: '🕹️ No scores yet',
        description: `The tournament is open and the board is empty. Be the first on the leaderboard: ${SITE}`,
        color: 0xffd800,
        url: SITE,
        footer: { text: 'Entertainment only. Not financial advice.' },
      }],
    };
  }

  const top = ranked.slice(0, 5).map((r, i) => `${MEDALS[i]} **${cleanName(r.name)}**: ${num(r.total)} pts`).join('\n');
  const fields = [
    { name: 'Players', value: String(players), inline: true },
    { name: 'Runs', value: String(runs), inline: true },
  ];
  if (best) {
    const g = GAME_NAMES[best.game] || String(best.game || 'game').slice(0, 20).replace(/[^\w -]/g, '');
    fields.push({ name: 'Best single run', value: `${cleanName(best.name)} · ${g} · ${num(best.score)} pts`, inline: false });
  }
  return {
    username: 'MAIGA Arcade Agent',
    allowed_mentions: { parse: [] },
    embeds: [{
      title: `🏆 ${live ? 'Live standings' : 'Final results'} · ${dateLabel}`,
      description: `${top}\n\nRanked by total points across all games.`,
      color: 0xffd800,
      url: SITE,
      fields,
      footer: { text: 'Entertainment only. Not financial advice. Prize rules are on geopolcoins.xyz.' },
      timestamp: new Date().toISOString(),
    }],
  };
}

function json(body, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
}

// compares two texts without stopping at the first difference
function same(a, b) {
  a = String(a || ''); b = String(b || '');
  let d = a.length ^ b.length;
  for (let i = 0; i < Math.max(a.length, b.length); i++) d |= (a.charCodeAt(i) || 0) ^ (b.charCodeAt(i) || 0);
  return d === 0;
}

async function sb(path) {
  const base = Deno.env.get('SUPABASE_URL');
  const key = Deno.env.get('SUPABASE_ANON_KEY');
  const res = await fetch(`${base}/rest/v1/${path}`, { headers: { apikey: key, Authorization: `Bearer ${key}` }, redirect:'error', signal:AbortSignal.timeout(10000) });
  if (!res.ok) { const why = (await res.text().catch(() => '')).slice(0, 200); throw new Error(`database ${res.status} on ${path.split('?')[0]}: ${why}`); }
  return res.json();
}

export async function handler(req) {
  if(req.method!=='POST')return json({error:'post_only'},405);
  const secret = Deno.env.get('AGENT_SECRET');
  if (!secret || secret.length < 16 || !same(req.headers.get('x-agent-secret'), secret)) {
    return json({ error: 'unauthorized' }, 401);
  }
  const dry = new URL(req.url).searchParams.get('dry_run') === '1';

  try {
    if(!dry&&!await requestBudget('arcade-recap'))return json({error:'daily_limit'},429);
    const t = await sb('tournaments?select=id,start_date,end_date,status&order=start_date.desc&limit=1');
    const tournament = t && t[0] ? t[0] : null;
    let entries = [];
    if (tournament) {
      for (let off = 0; off < 20000; off += 1000) {
        const rows = await sb(`tournament_entries?tournament_id=eq.${encodeURIComponent(tournament.id)}&select=pilot_name,score,game_type&limit=1000&offset=${off}`);
        entries = entries.concat(rows);
        if (rows.length < 1000) break;
      }
    }
    const message = buildMessage(tournament, entries);
    if (dry) return json({ ok: true, dry_run: true, message });

    const hook = Deno.env.get('DISCORD_WEBHOOK_URL') || '';
    if (!/^https:\/\/(discord|discordapp)\.com\/api\/webhooks\/\d+\/[\w-]+$/.test(hook)) {
      return json({ error: 'DISCORD_WEBHOOK_URL is missing or not a Discord webhook link' }, 500);
    }
    const res = await fetch(hook, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(message),redirect:'error',signal:AbortSignal.timeout(10000) });
    if (!res.ok) return json({ error: `discord answered ${res.status}` }, 502);
    return json({ ok: true, posted: true, players: summarize(entries).players, runs: entries.length });
  } catch (e) {
    return json({ error: String(e && e.message ? e.message : e) }, 500);
  }
}

Deno.serve(handler);

