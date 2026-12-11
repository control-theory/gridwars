// A small telemetry module: spans, log records and metric points collected
// during one tick, shaped as OTLP JSON, and handed to an exporter at the end.
// Nothing in here may throw into the tick.

type AttrValue = string | number | boolean | null | undefined;
export type Attrs = Record<string, AttrValue>;

const hex = (bytes: number) =>
  [...crypto.getRandomValues(new Uint8Array(bytes))].map((b) => b.toString(16).padStart(2, "0")).join("");

const nowNano = () => String(BigInt(Date.now()) * 1_000_000n);

function otlpAttrs(a: Attrs) {
  const out: { key: string; value: Record<string, unknown> }[] = [];
  for (const [key, v] of Object.entries(a)) {
    if (v === null || v === undefined) continue;
    if (typeof v === "boolean") out.push({ key, value: { boolValue: v } });
    else if (typeof v === "number") {
      out.push({ key, value: Number.isInteger(v) ? { intValue: String(v) } : { doubleValue: v } });
    } else out.push({ key, value: { stringValue: String(v) } });
  }
  return out;
}

export class Span {
  readonly spanId = hex(8);
  readonly start = nowNano();
  end_: string | null = null;
  status: { code: number; message?: string } = { code: 0 };
  constructor(
    readonly name: string,
    readonly parentSpanId: string | null,
    readonly kind: number,
    readonly attrs: Attrs,
  ) {}
  set(attrs: Attrs) {
    Object.assign(this.attrs, attrs);
    return this;
  }
  end(error?: string) {
    if (this.end_ !== null) return;
    this.end_ = nowNano();
    this.status = error ? { code: 2, message: error } : { code: 1 };
  }
}

const SEVERITY = { DEBUG: 5, INFO: 9, WARN: 13, ERROR: 17 } as const;

export class Telemetry {
  readonly traceId = hex(16);
  private spans: Span[] = [];
  private logs: Record<string, unknown>[] = [];
  private metrics: Record<string, unknown>[] = [];
  private readonly startNano = nowNano();
  private readonly resource = {
    attributes: otlpAttrs({ "service.name": "gridwar", "service.namespace": "gridwar", "service.version": "1" }),
  };
  private readonly scope = { name: "gridwar.tick" };

  /** kind: 1 internal, 2 server, 3 client. */
  span(name: string, parent: Span | null = null, attrs: Attrs = {}, kind = 1) {
    const s = new Span(name, parent?.spanId ?? null, kind, attrs);
    this.spans.push(s);
    return s;
  }

  log(severity: keyof typeof SEVERITY, body: string, attrs: Attrs = {}, span?: Span) {
    this.logs.push({
      timeUnixNano: nowNano(),
      severityNumber: SEVERITY[severity],
      severityText: severity,
      body: { stringValue: body },
      attributes: otlpAttrs(attrs),
      traceId: this.traceId,
      spanId: span?.spanId ?? this.spans[0]?.spanId ?? "",
    });
  }

  /** A value as it stands now. */
  gauge(name: string, value: number, unit: string, attrs: Attrs = {}) {
    this.metrics.push({
      name,
      unit,
      gauge: { dataPoints: [this.point(value, attrs)] },
    });
  }

  /** A count for this tick only (delta sum). */
  count(name: string, value: number, unit: string, attrs: Attrs = {}) {
    this.metrics.push({
      name,
      unit,
      sum: {
        aggregationTemporality: 1,
        isMonotonic: true,
        dataPoints: [{ ...this.point(value, attrs), startTimeUnixNano: this.startNano }],
      },
    });
  }

  private point(value: number, attrs: Attrs) {
    return {
      timeUnixNano: nowNano(),
      attributes: otlpAttrs(attrs),
      ...(Number.isInteger(value) ? { asInt: String(value) } : { asDouble: value }),
    };
  }

  /** The three OTLP request bodies. */
  payloads() {
    for (const s of this.spans) s.end();
    return {
      traces: {
        resourceSpans: [{
          resource: this.resource,
          scopeSpans: [{
            scope: this.scope,
            spans: this.spans.map((s) => ({
              traceId: this.traceId,
              spanId: s.spanId,
              ...(s.parentSpanId ? { parentSpanId: s.parentSpanId } : {}),
              name: s.name,
              kind: s.kind,
              startTimeUnixNano: s.start,
              endTimeUnixNano: s.end_,
              attributes: otlpAttrs(s.attrs),
              status: s.status,
            })),
          }],
        }],
      },
      logs: {
        resourceLogs: [{ resource: this.resource, scopeLogs: [{ scope: this.scope, logRecords: this.logs }] }],
      },
      metrics: {
        resourceMetrics: [{ resource: this.resource, scopeMetrics: [{ scope: this.scope, metrics: this.metrics }] }],
      },
    };
  }

  /** Hand everything to the exporter. Never throws. */
  async flush() {
    try {
      const p = this.payloads();
      console.log(JSON.stringify({ otlp: "traces", ...p.traces }));
      console.log(JSON.stringify({ otlp: "logs", ...p.logs }));
      console.log(JSON.stringify({ otlp: "metrics", ...p.metrics }));
      await Promise.resolve();
    } catch (e) {
      try {
        console.error("telemetry export failed", String(e));
      } catch { /* nothing left to do */ }
    }
  }
}
