import Link from "next/link";
import { Fragment } from "react";
import { PageHeader } from "@/components/page-header";
import { Stat } from "@/components/stat";
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table";
import { fmtDateTime, fmtNum, qualityWord } from "./format";
import type { Schemas } from "@/lib/api";
import { Empty } from "./states";
import { TracePlot } from "./trace-plot";

const th = "h-11 px-3 text-left text-[0.8125rem] font-medium text-muted-foreground";
const td = "h-11 px-3 text-left tnum";
const deg = (v?: number | null) => (v == null ? "n/a" : `${Math.round(v)}°`);
const mean = (xs: number[]) => xs.reduce((a, b) => a + b, 0) / xs.length;

/** speed_peaks in words: how many separate pushes the movement took (a plain count, no threshold). */
function steadiness(n?: number | null) {
  if (n == null) return "n/a";
  return n <= 1 ? "One smooth movement" : `${n} stops and starts`;
}

function qualityText(r: Schemas["RepOut"]) {
  if (r.quality == null) return r.pitch_range_deg == null && r.roll_range_deg == null ? "Not scored (grip level)" : "Reference rep, not scored";
  return `${Math.round(r.quality)}, ${qualityWord(r.quality)}`;
}

/** trace === null: no trace stored for this session (404). */
function Trace({ trace }: { trace: Schemas["Trace"] | null }) {
  if (trace === null) return <Empty>No signal trace is stored for this session (404). Only rep summaries are available.</Empty>;
  if (trace.points.length === 0) return <Empty>The stored trace has no samples.</Empty>;
  return <TracePlot trace={trace} />;
}

function duration(a: string, b?: string | null) {
  if (!b) return null;
  const s = Math.max(0, Math.round((new Date(b).getTime() - new Date(a).getTime()) / 1000));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
}

export function SessionView({ d, trace, patientName }: { d: Schemas["SessionDetail"]; trace: Schemas["Trace"] | null; patientName?: string }) {
  const len = duration(d.started_at, d.ended_at);
  const levels = [...new Set(d.reps.map((r) => r.level))].sort((a, b) => a - b);
  const forces = d.reps.map((r) => r.peak_load_kg).filter((v): v is number => v != null);
  const summary = [
    d.reps.length === 0 ? "No repetitions were recorded." : `${d.reps.length} repetitions on level${levels.length > 1 ? "s" : ""} ${levels.join(", ")}${len ? `, over ${len} (min:sec)` : ""}.`,
    d.mean_quality != null && `Average movement quality ${Math.round(d.mean_quality)} out of 100 (${qualityWord(d.mean_quality)}).`,
    forces.length > 0 && `Strongest grip ${Math.max(...forces).toFixed(1)} kg, average peak grip ${mean(forces).toFixed(1)} kg.`,
    !d.ended_at && "This session is still running.",
  ].filter(Boolean).join(" ");

  // Group consecutive reps by level and task for the table subheadings.
  const groups: { key: string; level: number; task: string; reps: typeof d.reps }[] = [];
  for (const r of d.reps) {
    const key = `${r.level}|${r.task}`;
    const g = groups[groups.length - 1];
    if (g && g.key === key) g.reps.push(r);
    else groups.push({ key, level: r.level, task: r.task, reps: [r] });
  }

  return (
    <div>
      <Link href={`/doctor/patients/${d.patient_id}`} className="-ml-1 mb-4 inline-flex min-h-11 items-center rounded-sm px-1 text-sm text-muted-foreground transition-colors hover:text-foreground focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ring">
        Back to patient
      </Link>
      <PageHeader
        title={patientName ? <Link href={`/doctor/patients/${d.patient_id}`} className="underline-offset-4 hover:underline focus-visible:outline-2 focus-visible:outline-ring">{patientName}</Link> : "Session"}
        description={`Session on ${fmtDateTime(d.started_at)}, device ${d.device_id}.`}
        className="mb-0"
      />

      <p className="max-w-3xl pt-6 text-base">{summary}</p>
      <dl className="grid grid-cols-2 gap-x-8 gap-y-6 border-b border-border py-8 md:grid-cols-5">
        <Stat label="Repetitions" value={d.reps.length} />
        <Stat label="Average movement quality" value={d.mean_quality == null ? "n/a" : Math.round(d.mean_quality)} note={qualityWord(d.mean_quality) ?? undefined} />
        <Stat label="Duration (min:sec)" value={len ?? "n/a"} />
        <Stat label="Average peak grip" value={forces.length ? mean(forces).toFixed(1) : "n/a"} unit={forces.length ? "kg" : undefined} />
        <Stat label="Wristband link" value={d.dropped_packets == null ? "n/a" : d.dropped_packets === 0 ? "No data lost" : `${d.dropped_packets} gaps`} />
      </dl>

      <section className="border-b border-border py-8" aria-labelledby="replay">
        <div className="mb-4 flex flex-wrap items-baseline justify-between gap-2">
          <h2 id="replay" className="text-xl">Signal replay</h2>
          <p className="text-[0.8125rem] text-muted-foreground">Forearm lift (pitch) and turn (roll) in degrees, grip force in kg. Scroll or drag the slider to zoom.</p>
        </div>
        <Trace trace={trace} />
      </section>

      <section className="py-8" aria-labelledby="reps">
        <h2 id="reps" className="mb-4 text-xl">Every repetition</h2>
        {d.reps.length === 0 ? (
          <Empty>No reps recorded in this session.</Empty>
        ) : (
          <Table className="text-sm">
            <TableHeader>
              <TableRow className="hover:bg-transparent">
                <TableHead className={th}>Rep</TableHead>
                <TableHead className={th}>Time</TableHead>
                <TableHead className={th}>Forearm turn</TableHead>
                <TableHead className={th}>Forearm lift</TableHead>
                <TableHead className={th}>Fastest turn</TableHead>
                <TableHead className={th}>Steadiness</TableHead>
                <TableHead className={th}>Peak grip</TableHead>
                <TableHead className={th}>Quality (0-100)</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {groups.map((g, gi) => (
                <Fragment key={`${g.key}-${gi}`}>
                  <TableRow className="hover:bg-transparent">
                    <TableCell colSpan={8} className="h-11 px-3 pt-4 align-bottom text-[0.8125rem] font-medium">
                      Level {g.level}
                      <span className="font-normal text-muted-foreground">, {g.task}</span>
                    </TableCell>
                  </TableRow>
                  {g.reps.map((r) => (
                    <TableRow key={r.id}>
                      <TableCell className={td}>{r.rep}</TableCell>
                      <TableCell className={td}>{fmtNum(r.duration_s)} s</TableCell>
                      <TableCell className={td}>{deg(r.roll_range_deg)}</TableCell>
                      <TableCell className={td}>{deg(r.pitch_range_deg)}</TableCell>
                      <TableCell className={td}>{r.peak_speed_dps == null ? "n/a" : `${Math.round(r.peak_speed_dps)}°/s`}</TableCell>
                      <TableCell className={td}>{steadiness(r.speed_peaks)}</TableCell>
                      <TableCell className={td}>{r.peak_load_kg == null ? "n/a" : `${r.peak_load_kg.toFixed(1)} kg`}</TableCell>
                      <TableCell className={r.quality == null ? `${td} text-muted-foreground` : td}>
                        {qualityText(r)}
                        {r.quality != null && <span className="block text-[0.75rem] text-muted-foreground">speed {fmtNum(r.timing_score, 0)}, steadiness {fmtNum(r.smoothness_score, 0)}</span>}
                      </TableCell>
                    </TableRow>
                  ))}
                </Fragment>
              ))}
            </TableBody>
          </Table>
        )}
      </section>
    </div>
  );
}
