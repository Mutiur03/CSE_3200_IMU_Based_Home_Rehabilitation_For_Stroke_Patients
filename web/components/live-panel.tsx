"use client";
// Live view of one patient (doctor and patient pages): session state, rolling pitch/roll, grip force, per-rep quality. Data: WS /ws/watch/{id} (server/ingest.py).
// Behind Caddy the WebSocket is same-origin; under `next dev` (port 3000, no /ws proxy) it goes straight to FastAPI on :8000.
import { useCallback, useEffect, useRef, useState } from "react";
import * as echarts from "echarts";
import { Stat } from "@/components/stat";
import { StatusPill } from "@/components/status-pill";
import type { Schemas } from "@/lib/api";
import { watchUrl } from "@/components/live-sync";

type Rep = Schemas["RepOut"];
type Session = { id: number; started_at: string } | null;
const WINDOW_S = 20; // rolling tilt window
const STALE_MS = 3000; // no tilt packet for this long = wristband not streaming

const color = (v: string) => getComputedStyle(document.documentElement).getPropertyValue(v).trim();

function useChart(opt: () => echarts.EChartsOption) {
  const ref = useRef<HTMLDivElement>(null);
  const chart = useRef<echarts.ECharts | null>(null);
  useEffect(() => {
    const c = (chart.current = echarts.init(ref.current!, undefined, { renderer: "svg" }));
    c.setOption(opt());
    const ro = new ResizeObserver(() => c.resize());
    ro.observe(ref.current!);
    return () => {
      ro.disconnect();
      c.dispose();
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);
  const set = useCallback((o: echarts.EChartsOption) => chart.current?.setOption(o), []); // stable: effects depend on it
  return [ref, set] as const;
}

function base() {
  const muted = color("--muted-foreground");
  const label = { color: muted, fontSize: 12 };
  return {
    animation: false,
    color: [color("--chart-1"), color("--chart-2")],
    grid: { left: 44, right: 12, top: 28, bottom: 32 },
    legend: { top: 0, right: 0, icon: "roundRect", itemWidth: 14, itemHeight: 3, textStyle: label },
    axis: { axisLabel: label, axisTick: { show: false }, axisLine: { lineStyle: { color: color("--border") } }, nameLocation: "middle" as const, nameGap: 22, nameTextStyle: label },
    grid_line: { lineStyle: { color: color("--border") } },
  };
}

export function LivePanel({ patientId }: { patientId: number }) {
  const [session, setSession] = useState<Session>(null);
  const [reps, setReps] = useState<Rep[]>([]);
  const [linked, setLinked] = useState(false); // WS open
  const [streaming, setStreaming] = useState(false);
  const [tilt, setTilt] = useState<{ pitch: number; roll: number; load: number | null } | null>(null);
  const [ended, setEnded] = useState<{ n_reps: number; mean_quality: number | null } | null>(null);
  const buf = useRef<[number, number, number, number | null][]>([]); // [t_s, pitch, roll, force kg | null]
  const last = useRef(0);

  const [tiltRef, setTilt_] = useChart(() => {
    const b = base();
    return {
      animation: false,
      color: b.color,
      grid: { ...b.grid, top: 40 },
      legend: b.legend,
      xAxis: { ...b.axis, type: "value", min: -WINDOW_S, max: 0, name: "seconds ago", splitLine: { show: false } },
      yAxis: { ...b.axis, type: "value", name: "deg", nameLocation: "end", nameGap: 12, axisLine: { show: false }, splitLine: b.grid_line },
      series: [
        { name: "Pitch", type: "line", showSymbol: false, lineStyle: { width: 1.5 } },
        { name: "Roll", type: "line", showSymbol: false, lineStyle: { width: 1.5 } },
      ],
    };
  });
  const [forceRef, setForce] = useChart(() => {
    const b = base();
    return {
      animation: false,
      color: [color("--chart-3") || b.color[0]],
      grid: b.grid,
      xAxis: { ...b.axis, type: "value", min: -WINDOW_S, max: 0, name: "seconds ago", splitLine: { show: false } },
      yAxis: { ...b.axis, type: "value", min: 0, name: "kg", nameLocation: "end", nameGap: 12, axisLine: { show: false }, splitLine: b.grid_line },
      series: [{ name: "Force", type: "line", showSymbol: false, lineStyle: { width: 1.5 }, areaStyle: { opacity: 0.12 } }],
    };
  });
  const [repRef, setRepOpt] = useChart(() => {
    const b = base();
    return {
      animation: false,
      color: b.color,
      grid: b.grid,
      xAxis: { ...b.axis, type: "category", name: "rep" },
      yAxis: { ...b.axis, type: "value", min: 0, max: 100, axisLine: { show: false }, splitLine: b.grid_line },
      series: [{ type: "line", symbolSize: 6, lineStyle: { width: 1.5 } }],
    };
  });

  useEffect(() => {
    let ws: WebSocket | null = null;
    let retry: ReturnType<typeof setTimeout>;
    let closed = false;
    const connect = () => {
      ws = new WebSocket(watchUrl(patientId));
      ws.onopen = () => setLinked(true);
      ws.onclose = () => {
        setLinked(false);
        if (!closed) retry = setTimeout(connect, 2000);
      };
      ws.onmessage = (e) => {
        const m = JSON.parse(e.data);
        if (m.type === "hello") {
          setSession(m.session);
          setReps(m.reps);
          setEnded(null);
        } else if (m.type === "tilt") {
          last.current = Date.now();
          buf.current.push([Date.now() / 1000, m.pitch, m.roll, m.load ?? null]); // browser clock: only relative age is drawn
          setTilt({ pitch: m.pitch, roll: m.roll, load: m.load ?? null });
        } else if (m.type === "rep") {
          setReps((r) => [...r, { ...m, id: r.length, ts: new Date(m.ts).toISOString() }]);
          setSession((s) => s ?? { id: -1, started_at: new Date().toISOString() }); // a rep implies an open session
          setEnded(null);
        } else if (m.type === "session") {
          if (m.open) {
            setSession({ id: m.id, started_at: m.started_at });
            setReps([]);
            setEnded(null);
          } else {
            setSession(null);
            setEnded({ n_reps: m.n_reps, mean_quality: m.mean_quality });
          }
        }
      };
    };
    connect();
    return () => {
      closed = true;
      clearTimeout(retry);
      ws?.close();
    };
  }, [patientId]);

  // 5 Hz redraw + staleness check, so a fast stream does not re-render React per packet.
  useEffect(() => {
    const id = setInterval(() => {
      const now = Date.now() / 1000;
      buf.current = buf.current.filter((p) => p[0] > now - WINDOW_S - 1);
      setStreaming(Date.now() - last.current < STALE_MS);
      const pts = (i: 1 | 2) => buf.current.map((p) => [p[0] - now, p[i]]);
      setTilt_({ series: [{ data: pts(1) }, { data: pts(2) }] });
      setForce({ series: [{ data: buf.current.filter((p) => p[3] != null).map((p) => [p[0] - now, p[3]]) }] });
    }, 200);
    return () => clearInterval(id);
  }, [setTilt_, setForce]);

  useEffect(() => {
    setRepOpt({ xAxis: { data: reps.map((_, i) => i + 1) }, series: [{ data: reps.map((r) => r.quality) }] });
  }, [reps, setRepOpt]);

  const scored = reps.filter((r) => r.quality != null);
  const mean = scored.length ? scored.reduce((a, r) => a + r.quality!, 0) / scored.length : null;
  const latest = reps[reps.length - 1];
  const lastForce = [...reps].reverse().find((r) => r.peak_load_kg != null)?.peak_load_kg;
  const state: ["neutral" | "moss", string] = !linked ? ["neutral", "Reconnecting"] : session ? ["moss", "Session running"] : ["neutral", "No session running"];

  return (
    <section aria-labelledby="live-h" className="border-b border-border pb-10">
      <div className="mb-4 flex flex-wrap items-center gap-x-4 gap-y-2">
        <h2 id="live-h" className="text-[1.5rem] leading-tight">Live</h2>
        <StatusPill tone={state[0]}>{state[1]}</StatusPill>
        <StatusPill tone={streaming ? "moss" : "amber"}>{streaming ? "Wristband streaming" : "Wristband silent"}</StatusPill>
        {session && <span className="text-[0.8125rem] text-muted-foreground">Started {new Date(session.started_at).toLocaleTimeString()}</span>}
      </div>
      {ended && <p role="status" className="mb-4 text-sm">Session finished: {ended.n_reps} reps, mean quality {ended.mean_quality?.toFixed(1) ?? "n/a"}.</p>}
      <dl className="mb-6 grid grid-cols-2 gap-x-8 gap-y-4 md:grid-cols-4 xl:grid-cols-7">
        <Stat label="Reps this session" value={reps.length} />
        <Stat label="Mean quality" value={mean == null ? "n/a" : mean.toFixed(1)} />
        <Stat label="Level" value={latest?.level ?? "n/a"} note={latest?.task} />
        <Stat label="Pitch" value={tilt ? Math.round(tilt.pitch) || 0 : "n/a"} unit="deg" />
        <Stat label="Roll" value={tilt ? Math.round(tilt.roll) || 0 : "n/a"} unit="deg" />
        <Stat label="Force now" value={tilt?.load != null ? tilt.load.toFixed(2) : "n/a"} unit={tilt?.load != null ? "kg" : undefined} />
        <Stat label="Last peak force" value={lastForce != null ? lastForce.toFixed(2) : "n/a"} unit={lastForce != null ? "kg" : undefined} />
      </dl>
      <div className="grid gap-8 lg:grid-cols-[3fr_2fr]">
        <figure>
          <figcaption className="mb-1 text-[0.8125rem] text-muted-foreground">Pitch and roll, last {WINDOW_S} seconds</figcaption>
          <div ref={tiltRef} className="h-64 w-full" role="img" aria-label="Live pitch and roll" />
        </figure>
        <figure>
          <figcaption className="mb-1 text-[0.8125rem] text-muted-foreground">Movement quality per rep (a task&apos;s first rep has no score)</figcaption>
          <div ref={repRef} className="h-64 w-full" role="img" aria-label="Quality of each rep this session" />
        </figure>
        <figure className="lg:col-span-2">
          <figcaption className="mb-1 text-[0.8125rem] text-muted-foreground">
            Grip force on the load cell, last {WINDOW_S} seconds{tilt?.load == null && " (no load cell data right now)"}
          </figcaption>
          <div ref={forceRef} className="h-48 w-full" role="img" aria-label="Live grip force" />
        </figure>
      </div>
    </section>
  );
}
