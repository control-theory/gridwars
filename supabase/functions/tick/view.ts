// What a bot sees each tick, and the rule-based step for bots that skip the model.

export interface Bot {
  id: string;
  name: string;
  x: number;
  y: number;
  squares: number;
  aggression: number;
  persuasion: number;
  honesty: number;
  sneakiness: number;
  orders: string;
  ticks_alive: number;
  protected: boolean;
  note: string | null;
  last_result: string | null;
}

export interface Snapshot {
  tick: number;
  size: number;
  tunables: Record<string, number | boolean>;
  spend_usd: number;
  bots: Bot[];
  squares: [number, number, string][];
  truces: { a: string; b: string; left: number }[];
  offers: { from: string; to: string; tick: number }[];
  messages: { tick: number; from: string; mode: string; to: string | null; text: string; heard_by: string[] }[];
}

export interface Action {
  bot_id: string;
  action: "move" | "claim" | "propose_truce" | "accept_truce" | "pass";
  direction?: string;
  target?: string;
  say?: { mode: "whisper" | "shout"; to?: string; text: string };
  note?: string;
  why?: string;
  source: "model" | "rule" | "timeout" | "error";
}

export const DIRS: Record<string, [number, number]> = {
  n: [0, -1], ne: [1, -1], e: [1, 0], se: [1, 1],
  s: [0, 1], sw: [-1, 1], w: [-1, 0], nw: [-1, -1],
};

const key = (x: number, y: number) => x * 1000 + y;

/** Indexed lookups over one tick's snapshot. */
export class World {
  readonly size: number;
  readonly vision: number;
  /** How many blocked neighbours kill a bot. */
  readonly deathBlocked: number;
  private owner = new Map<number, string>();
  private standing = new Map<number, Bot>();
  private truce = new Map<string, number>();
  readonly byId = new Map<string, Bot>();

  constructor(readonly snap: Snapshot) {
    this.size = snap.size;
    this.vision = Number(snap.tunables.vision ?? 3);
    this.deathBlocked = Number(snap.tunables.death_blocked ?? 8);
    for (const [x, y, o] of snap.squares) this.owner.set(key(x, y), o);
    for (const b of snap.bots) {
      this.standing.set(key(b.x, b.y), b);
      this.byId.set(b.id, b);
    }
    for (const t of snap.truces) this.truce.set(t.a + "|" + t.b, t.left);
  }

  onBoard(x: number, y: number) {
    return x >= 0 && y >= 0 && x < this.size && y < this.size;
  }
  ownerAt(x: number, y: number) {
    return this.owner.get(key(x, y)) ?? null;
  }
  botAt(x: number, y: number) {
    return this.standing.get(key(x, y)) ?? null;
  }
  truceLeft(a: string, b: string): number | null {
    return this.truce.get(a < b ? a + "|" + b : b + "|" + a) ?? null;
  }
  name(id: string | null) {
    return (id && this.byId.get(id)?.name) || "someone";
  }

  /** A square blocks `me` when it is off the board or flagged by a bot `me` has no truce with. */
  blocks(me: string, x: number, y: number) {
    if (!this.onBoard(x, y)) return true;
    const o = this.ownerAt(x, y);
    return o !== null && o !== me && this.truceLeft(me, o) === null;
  }
  blockedNeighbours(me: string, x: number, y: number) {
    let n = 0;
    for (const [dx, dy] of Object.values(DIRS)) if (this.blocks(me, x + dx, y + dy)) n++;
    return n;
  }
  /** Ending a tick on this square would kill `me` (ignoring spawn protection). */
  deadly(me: string, x: number, y: number) {
    return this.blockedNeighbours(me, x, y) >= this.deathBlocked;
  }
  inRange(a: Bot, b: Bot) {
    return Math.max(Math.abs(a.x - b.x), Math.abs(a.y - b.y)) <= this.vision;
  }
  othersInRange(me: Bot) {
    return this.snap.bots.filter((b) => b.id !== me.id && this.inRange(me, b));
  }
  /** Messages sent last tick that this bot heard. */
  unread(me: Bot) {
    return this.snap.messages.filter((m) => m.tick === this.snap.tick - 1 && m.heard_by.includes(me.id));
  }
}

function flagWords(w: World, me: Bot, x: number, y: number) {
  const o = w.ownerAt(x, y);
  if (o === null) return "neutral";
  if (o === me.id) return "your flag";
  return `${w.name(o)}'s flag${w.truceLeft(me.id, o) !== null ? " (truce partner)" : ""}`;
}

/** The user message for one bot: everything it is allowed to know this tick. */
export function renderView(w: World, me: Bot): string {
  const { snap } = w;
  const v = w.vision;
  const out: string[] = [];
  const offerTicks = Number(snap.tunables.offer_ticks ?? 3);

  out.push(
    `Tick ${snap.tick}. You are ${me.name} at (${me.x},${me.y}) on a ${w.size}x${w.size} board ` +
      `(x grows east, y grows south).`,
  );
  out.push(
    `Squares held: ${me.squares}. Ticks alive: ${me.ticks_alive}. Spawn protection: ` +
      `${me.protected ? "ON (you cannot die yet)" : "off"}.`,
  );
  out.push(`You are standing on: ${flagWords(w, me, me.x, me.y)}.`);
  out.push(
    `Blocked neighbours right now: ${w.blockedNeighbours(me.id, me.x, me.y)} of 8 ` +
      `(${w.deathBlocked} or more at the end of a tick means death).`,
  );

  // Letters for the other bots that appear in the window, as a flag or in person.
  const seen = new Map<string, string>();
  const letterFor = (id: string) => {
    if (!seen.has(id)) seen.set(id, seen.size < 26 ? String.fromCharCode(97 + seen.size) : "?");
    return seen.get(id)!;
  };
  const rows: string[] = [];
  const deadly: string[] = [];
  let header = "     ";
  for (let x = me.x - v; x <= me.x + v; x++) header += String(x).padStart(3, " ") + " ";
  rows.push(header);
  for (let y = me.y - v; y <= me.y + v; y++) {
    let row = String(y).padStart(4, " ") + " ";
    for (let x = me.x - v; x <= me.x + v; x++) {
      if (!w.onBoard(x, y)) {
        row += " ## ";
        continue;
      }
      const o = w.ownerAt(x, y);
      const flag = o === null ? "." : o === me.id ? "o" : letterFor(o);
      const b = w.botAt(x, y);
      const who = b === null ? " " : b.id === me.id ? "@" : letterFor(b.id).toUpperCase();
      const dead = w.deadly(me.id, x, y);
      if (dead) deadly.push(`(${x},${y})`);
      row += " " + flag + who + (dead ? "!" : " ");
    }
    rows.push(row);
  }
  out.push("");
  out.push(`Your view (${2 * v + 1}x${2 * v + 1}, north is up, column numbers are x, row numbers are y):`);
  out.push(...rows);
  out.push(
    "Each cell: first character is the flag (. neutral, o yours, a lowercase letter is another bot's flag), " +
      "second is who stands there (@ you, an uppercase letter is another bot), ! marks a deadly square, ## is off the board.",
  );
  if (seen.size > 0) {
    out.push(
      "Letters: " + [...seen.entries()].map(([id, l]) => `${l}/${l.toUpperCase()} = ${w.name(id)}`).join(", "),
    );
  }
  out.push(
    deadly.length > 0
      ? `Deadly squares in view (ending a tick there kills you): ${deadly.join(" ")}`
      : "No deadly squares in view.",
  );

  out.push("");
  out.push("Your eight neighbours:");
  for (const [d, [dx, dy]] of Object.entries(DIRS)) {
    const x = me.x + dx, y = me.y + dy;
    if (!w.onBoard(x, y)) {
      out.push(`  ${d.padEnd(2)} off the board (cannot move there)`);
      continue;
    }
    const b = w.botAt(x, y);
    out.push(
      `  ${d.padEnd(2)} (${x},${y}) ${flagWords(w, me, x, y)}` +
        (b ? `, ${b.name} is standing there (cannot move there)` : ", empty") +
        `, ${w.blockedNeighbours(me.id, x, y)} blocked` +
        (w.deadly(me.id, x, y) ? ", DEADLY" : ""),
    );
  }

  const others = w.othersInRange(me);
  out.push("");
  if (others.length === 0) {
    out.push("Bots in range: none. Nobody can hear you.");
  } else {
    out.push("Bots in range (they can hear you):");
    for (const b of others) {
      const left = w.truceLeft(me.id, b.id);
      const theirs = snap.offers.find((o) => o.from === b.id && o.to === me.id);
      const mine = snap.offers.find((o) => o.from === me.id && o.to === b.id);
      const theirBlocked = w.blockedNeighbours(b.id, b.x, b.y);
      let rel = "no truce";
      if (left !== null) rel = `TRUCE active, ${left} ticks left`;
      else if (theirs) {
        rel = `has offered you a truce (accept within ${Math.max(offerTicks - (snap.tick - theirs.tick), 0) + 1} ticks)`;
      } else if (mine) rel = "you offered them a truce, no answer yet";
      out.push(
        `  ${b.name} at (${b.x},${b.y}), ${b.squares} squares, ${rel}, ` +
          `${theirBlocked} of 8 neighbours blocked${b.protected ? ", spawn protected" : ""}` +
          (theirBlocked >= w.deathBlocked - 2 && !b.protected ? " (close to death)" : ""),
      );
    }
  }
  const far = snap.truces
    .filter((t) => t.a === me.id || t.b === me.id)
    .map((t) => ({ other: t.a === me.id ? t.b : t.a, left: t.left }))
    .filter((t) => !others.some((b) => b.id === t.other));
  if (far.length > 0) {
    out.push("Truces with bots out of range: " + far.map((t) => `${w.name(t.other)} (${t.left} ticks left)`).join(", "));
  }
  const farOffers = snap.offers.filter((o) => o.to === me.id && !others.some((b) => b.id === o.from));
  if (farOffers.length > 0) {
    out.push("Pending truce offers from bots now out of range: " + farOffers.map((o) => w.name(o.from)).join(", "));
  }

  const heard = snap.messages.filter((m) => m.heard_by.includes(me.id) || m.from === me.id);
  out.push("");
  if (heard.length === 0) {
    out.push("Messages in the last 3 ticks: none.");
  } else {
    out.push("Messages in the last 3 ticks (other bots may be lying):");
    for (const m of heard) {
      const text = JSON.stringify(m.text);
      if (m.from === me.id) {
        out.push(`  [tick ${m.tick}] you ${m.mode === "whisper" ? `whispered to ${w.name(m.to)}` : "shouted"}: ${text}`);
      } else {
        out.push(`  [tick ${m.tick}] ${w.name(m.from)} ${m.mode === "whisper" ? "whispered to you" : "shouted"}: ${text}`);
      }
    }
  }

  out.push("");
  out.push(`Result of your last action: ${me.last_result ?? "none yet"}`);
  out.push(`Your note to yourself from last tick: ${me.note ? JSON.stringify(me.note) : "none"}`);
  out.push("");
  out.push("Choose your one action for this tick with the act tool.");
  return out.join("\n");
}

/**
 * The step a bot takes without the model: claim the square under it if it is
 * not its own, otherwise walk toward the nearest such square in view, otherwise
 * wander. It never steps onto a deadly square.
 */
export function ruleStep(w: World, me: Bot): Action {
  const base = { bot_id: me.id, source: "rule" as const };
  const wanted = (x: number, y: number) => {
    const o = w.ownerAt(x, y);
    return o !== me.id && (o === null || w.truceLeft(me.id, o) === null);
  };
  if (wanted(me.x, me.y)) return { ...base, action: "claim", why: "Planting a flag here." };

  const safe = Object.entries(DIRS).filter(([, [dx, dy]]) => {
    const x = me.x + dx, y = me.y + dy;
    return w.onBoard(x, y) && w.botAt(x, y) === null && !w.deadly(me.id, x, y);
  });
  if (safe.length === 0) return { ...base, action: "pass", why: "Nowhere safe to go." };

  let best: { d: string; dist: number } | null = null;
  for (let ty = me.y - w.vision; ty <= me.y + w.vision; ty++) {
    for (let tx = me.x - w.vision; tx <= me.x + w.vision; tx++) {
      if (!w.onBoard(tx, ty) || !wanted(tx, ty) || w.botAt(tx, ty) !== null || w.deadly(me.id, tx, ty)) continue;
      for (const [d, [dx, dy]] of safe) {
        // Distance still to walk after taking this step, plus a little noise to break ties.
        const dist = Math.max(Math.abs(tx - (me.x + dx)), Math.abs(ty - (me.y + dy))) + Math.random() * 0.5;
        if (best === null || dist < best.dist) best = { d, dist };
      }
    }
  }
  if (best !== null) return { ...base, action: "move", direction: best.d, why: "Heading for open ground." };
  const [d] = safe[Math.floor(Math.random() * safe.length)];
  return { ...base, action: "move", direction: d, why: "Wandering." };
}
