// Grid War tick: begin the tick in the database, let every bot decide (model or
// rule-based step), resolve all actions in one call, record telemetry.

import Anthropic from "npm:@anthropic-ai/sdk";
import { createClient } from "npm:@supabase/supabase-js@2";
import { ACT_TOOL, personaPrompt, rulesPrompt } from "./prompt.ts";
import { type Span, Telemetry } from "./telemetry.ts";
import { type Action, type Bot, DIRS, renderView, ruleStep, type Snapshot, World } from "./view.ts";

const MODEL = "claude-haiku-5-5";
const MAX_OUTPUT_TOKENS = 400;
// Dollars per million tokens for prompts up to 100K tokens.
const PRICE = { input: 0.10, output: 0.50, cacheWrite: 0.125, cacheRead: 0.01 };

function secretKey(): string {
  const keys = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (keys) {
    try {
      const k = JSON.parse(keys).default;
      if (k) return k;
    } catch { /* fall through to the legacy key */ }
  }
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
}

const db = createClient(Deno.env.get("SUPABASE_URL")!, secretKey(), {
  auth: { persistSession: false, autoRefreshToken: false },
});
// Reads ANTHROPIC_API_KEY from the function's secrets.
const anthropic = new Anthropic();

interface Usage {
  tokens_in: number;
  tokens_out: number;
  cost_usd: number;
}
interface Decision {
  action: Action;
  usage: Usage | null;
  outcome: "ok" | "error" | "timeout" | "rule";
}

function sameSecret(a: string, b: string) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

/** Turn the model's tool input into an action the database understands. */
function toAction(bot: Bot, input: Record<string, unknown>): Action {
  const str = (v: unknown) => (typeof v === "string" && v.trim() !== "" ? v.trim() : undefined);
  const known = ["move", "claim", "propose_truce", "accept_truce", "pass"];
  const action = (known.includes(String(input.action)) ? String(input.action) : "pass") as Action["action"];
  const a: Action = { bot_id: bot.id, action, source: "model", why: str(input.why), note: str(input.note) };
  const dir = str(input.direction)?.toLowerCase();
  if (action === "move" && dir && dir in DIRS) a.direction = dir;
  if (action === "propose_truce" || action === "accept_truce") a.target = str(input.target);
  const text = str(input.say_text);
  if (text && (input.say_mode === "whisper" || input.say_mode === "shout")) {
    a.say = { mode: input.say_mode, to: str(input.say_to), text };
  }
  return a;
}

async function decide(
  tel: Telemetry,
  root: Span,
  rules: string,
  world: World,
  bot: Bot,
  timeoutMs: number,
  faultPct: number,
): Promise<Decision> {
  const span = tel.span(`chat ${MODEL}`, root, {
    "gen_ai.operation.name": "chat",
    "gen_ai.provider.name": "anthropic",
    "gen_ai.system": "anthropic",
    "gen_ai.request.model": MODEL,
    "gen_ai.request.max_tokens": MAX_OUTPUT_TOKENS,
    "gridwar.bot.name": bot.name,
    "gridwar.bot.id": bot.id,
    "gridwar.tick": world.snap.tick,
  }, 3);
  try {
    if (faultPct > 0 && Math.random() * 100 < faultPct) {
      span.set({ "gridwar.fault.injected": true });
      throw new Error("injected fault: fault_model_error_pct");
    }
    const res = await anthropic.messages.create({
      model: MODEL,
      max_tokens: MAX_OUTPUT_TOKENS,
      thinking: { type: "disabled" },
      output_config: { effort: "low" },
      system: [
        { type: "text", text: rules, cache_control: { type: "ephemeral" } },
        { type: "text", text: personaPrompt(bot) },
      ],
      tools: [ACT_TOOL],
      tool_choice: { type: "tool", name: ACT_TOOL.name },
      messages: [{ role: "user", content: renderView(world, bot) }],
    }, { timeout: timeoutMs, maxRetries: 0 });

    const u = res.usage;
    const cacheWrite = u.cache_creation_input_tokens ?? 0;
    const cacheRead = u.cache_read_input_tokens ?? 0;
    const usage: Usage = {
      tokens_in: u.input_tokens + cacheWrite + cacheRead,
      tokens_out: u.output_tokens,
      cost_usd: (u.input_tokens * PRICE.input + cacheWrite * PRICE.cacheWrite + cacheRead * PRICE.cacheRead +
        u.output_tokens * PRICE.output) / 1_000_000,
    };
    span.set({
      "gen_ai.response.model": res.model,
      "gen_ai.response.id": res.id,
      "gen_ai.response.finish_reasons": res.stop_reason ?? "",
      "gen_ai.usage.input_tokens": usage.tokens_in,
      "gen_ai.usage.output_tokens": usage.tokens_out,
      "gen_ai.usage.cache_read_input_tokens": cacheRead,
      "gridwar.cost_usd": usage.cost_usd,
    });

    const call = res.content.find((b) => b.type === "tool_use");
    if (res.stop_reason === "refusal" || res.stop_reason === "max_tokens" || !call || call.type !== "tool_use") {
      const reason = `no usable reply (stop_reason ${res.stop_reason})`;
      span.set({ "gridwar.outcome": "error", "error.type": "bad_reply" });
      span.end(reason);
      tel.log("ERROR", `${bot.name}: model gave ${reason}`, { "gridwar.bot.name": bot.name }, span);
      return { action: { bot_id: bot.id, action: "pass", source: "error" }, usage, outcome: "error" };
    }
    const action = toAction(bot, call.input as Record<string, unknown>);
    span.set({ "gridwar.outcome": "ok", "gridwar.action": action.action });
    span.end();
    return { action, usage, outcome: "ok" };
  } catch (e) {
    const timedOut = e instanceof Anthropic.APIConnectionTimeoutError;
    const type = timedOut
      ? "timeout"
      : e instanceof Anthropic.APIError
      ? `api_error_${e.status ?? "unknown"}`
      : e instanceof Error && e.message.startsWith("injected fault")
      ? "injected_fault"
      : "error";
    const msg = e instanceof Error ? e.message : String(e);
    span.set({ "gridwar.outcome": timedOut ? "timeout" : "error", "error.type": type });
    span.end(msg);
    tel.log("ERROR", `${bot.name}: model call failed (${type}): ${msg}`, {
      "gridwar.bot.name": bot.name,
      "error.type": type,
    }, span);
    return {
      action: { bot_id: bot.id, action: "pass", source: timedOut ? "timeout" : "error" },
      usage: null,
      outcome: timedOut ? "timeout" : "error",
    };
  }
}

Deno.serve(async (req) => {
  const expected = Deno.env.get("TICK_SECRET") ?? "";
  if (expected === "" || !sameSecret(req.headers.get("x-tick-secret") ?? "", expected)) {
    return new Response(JSON.stringify({ error: "unauthorized" }), { status: 401 });
  }
  let force = false;
  try {
    force = (await req.json())?.force === true;
  } catch { /* an empty body is fine */ }

  const started = Date.now();
  const tel = new Telemetry();
  const root = tel.span("gridwar.tick", null, {}, 2);
  try {
    const begin = await db.rpc("tick_begin", { p_force: force });
    if (begin.error) throw new Error(`tick_begin: ${begin.error.message}`);
    const snap = begin.data as Snapshot & { skipped?: boolean; reason?: string };
    if (snap.skipped) {
      return Response.json({ skipped: true, reason: snap.reason, tick: snap.tick });
    }

    const t = snap.tunables;
    const world = new World(snap);
    const overCeiling = Number(snap.spend_usd) >= Number(t.spend_ceiling_usd ?? 10);
    const skipAlone = t.skip_model_when_alone !== false;
    const rules = rulesPrompt(t, snap.size);
    root.set({ "gridwar.tick": snap.tick, "gridwar.bots.alive": snap.bots.length, "gridwar.spend_ceiling_reached": overCeiling });
    if (overCeiling) {
      tel.log("WARN", `spend ceiling reached ($${snap.spend_usd}); every bot takes the rule-based step`, {});
    }

    const decisions = await Promise.all(snap.bots.map((bot): Promise<Decision> => {
      const alone = world.othersInRange(bot).length === 0 && world.unread(bot).length === 0;
      if (overCeiling || (skipAlone && alone)) {
        return Promise.resolve({ action: ruleStep(world, bot), usage: null, outcome: "rule" });
      }
      return decide(tel, root, rules, world, bot, Number(t.model_timeout_ms ?? 8000), Number(t.fault_model_error_pct ?? 0));
    }));

    const usage = { cost_usd: 0, tokens_in: 0, tokens_out: 0, model_calls: 0 };
    let errors = 0, timeouts = 0;
    for (const d of decisions) {
      if (d.outcome !== "rule") usage.model_calls++;
      if (d.outcome === "error") errors++;
      if (d.outcome === "timeout") timeouts++;
      if (d.usage) {
        usage.cost_usd += d.usage.cost_usd;
        usage.tokens_in += d.usage.tokens_in;
        usage.tokens_out += d.usage.tokens_out;
      }
    }

    const resolveSpan = tel.span("gridwar.resolve", root, {
      "db.system.name": "postgresql",
      "db.operation.name": "tick_resolve",
      "gridwar.tick": snap.tick,
      "gridwar.fault.resolve_delay_ms": Number(t.fault_resolve_delay_ms ?? 0),
    }, 3);
    const resolved = await db.rpc("tick_resolve", {
      p_tick: snap.tick,
      p_actions: decisions.map((d) => d.action),
      p_usage: usage,
    });
    if (resolved.error || resolved.data?.ok !== true) {
      const msg = resolved.error?.message ?? `rejected: ${resolved.data?.reason}`;
      resolveSpan.end(msg);
      throw new Error(`tick_resolve: ${msg}`);
    }
    resolveSpan.end();
    // deno-lint-ignore no-explicit-any
    const r = resolved.data as any;

    for (const a of r.actions) {
      tel.log(a.ok ? "INFO" : "WARN", `${a.name} ${a.ok ? "" : "REFUSED "}${a.action}: ${a.result}`, {
        "gridwar.bot.name": a.name,
        "gridwar.action": a.action,
        "gridwar.action.ok": a.ok,
        "gridwar.action.source": a.source,
        "gridwar.tick": snap.tick,
      });
    }
    for (const m of r.messages) {
      tel.log("INFO", `${m.name} ${m.mode === "whisper" ? `whispers to ${m.to}` : "shouts"}: ${m.text}`, {
        "gridwar.bot.name": m.name,
        "gridwar.message.mode": m.mode,
        "gridwar.message.to": m.to,
        "gridwar.tick": snap.tick,
      });
    }
    for (const m of r.refused_messages) {
      tel.log("WARN", `${m.name} REFUSED say: ${m.reason}`, { "gridwar.bot.name": m.name, "gridwar.tick": snap.tick });
    }
    for (const d of r.deaths) {
      tel.log("WARN", `${d.name} died at (${d.x},${d.y}), boxed in by ${d.killers.join(", ")}; lost ${d.squares_lost} squares`, {
        "gridwar.bot.name": d.name,
        "gridwar.death.killers": d.killers.join(","),
        "gridwar.death.squares_lost": d.squares_lost,
        "gridwar.tick": snap.tick,
      });
    }

    const duration = Date.now() - started;
    tel.gauge("gridwar.bots.alive", r.bots_alive, "{bot}");
    tel.gauge("gridwar.squares.claimed", r.squares_claimed, "{square}");
    tel.gauge("gridwar.squares.neutral", r.squares_neutral, "{square}");
    tel.gauge("gridwar.truces.active", r.truces_active, "{truce}");
    tel.gauge("gridwar.spend", Number(r.spend_usd), "USD");
    tel.gauge("gridwar.tick.duration", duration, "ms");
    tel.count("gridwar.kills", r.kills, "{kill}");
    tel.count("gridwar.deaths", r.deaths.length, "{death}");
    tel.count("gridwar.messages", r.messages.length, "{message}");
    tel.count("gridwar.model.calls", usage.model_calls, "{call}");
    tel.count("gridwar.model.errors", errors, "{error}");
    tel.count("gridwar.model.timeouts", timeouts, "{timeout}");
    tel.count("gridwar.tokens.input", usage.tokens_in, "{token}");
    tel.count("gridwar.tokens.output", usage.tokens_out, "{token}");
    root.set({
      "gridwar.model.calls": usage.model_calls,
      "gridwar.model.errors": errors,
      "gridwar.model.timeouts": timeouts,
      "gridwar.cost_usd": usage.cost_usd,
    });
    root.end();
    await tel.flush();

    return Response.json({
      tick: snap.tick,
      ms: duration,
      bots: r.bots_alive,
      model_calls: usage.model_calls,
      errors,
      timeouts,
      cost_usd: usage.cost_usd,
      spend_usd: Number(r.spend_usd),
      deaths: r.deaths.length,
      messages: r.messages.length,
    });
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    tel.log("ERROR", `tick failed: ${msg}`, {});
    root.end(msg);
    await tel.flush();
    return Response.json({ error: msg }, { status: 500 });
  }
});
