"use client";
// Voice and video notes. Every control is a tap (no press-and-hold): patients may have weak grip or tremor.
// Voice notes are drawn as a signal trace, the same visual language as the movement traces elsewhere in Arc.
import { useEffect, useId, useRef, useState } from "react";
import { Pause, Play, RotateCcw, Send, Square, Video, X } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogTitle } from "@/components/ui/dialog";

export const fmtDur = (s: number) => (Number.isFinite(s) ? `${Math.floor(s / 60)}:${String(Math.floor(s % 60)).padStart(2, "0")}` : "0:00");

const N = 56; // trace points per voice note

/** Smooth zig-zag path through peaks (0..1), alternating above/below the midline like a raw signal. */
function tracePath(peaks: number[], w = 200, h = 40) {
  const mid = h / 2;
  const pts = peaks.map((p, i) => [(i / Math.max(1, peaks.length - 1)) * w, mid + (i % 2 ? 1 : -1) * Math.max(0.04, p) * (mid - 2)]);
  return pts.reduce((d, [x, y], i) => {
    if (i === 0) return `M${x},${y}`;
    const [px, py] = pts[i - 1];
    return `${d} Q${px},${py} ${(px + x) / 2},${(py + y) / 2}`;
  }, "") + ` L${w},${mid}`;
}

function Trace({ peaks, progress = 1, className = "" }: { peaks: number[]; progress?: number; className?: string }) {
  const id = `trace${useId()}`;
  const d = tracePath(peaks);
  return (
    <svg viewBox="0 0 200 40" preserveAspectRatio="none" className={`h-10 w-full overflow-visible ${className}`} aria-hidden="true">
      <clipPath id={id}>
        <rect width={200 * progress} height="40" />
      </clipPath>
      <path d={d} fill="none" stroke="currentColor" strokeOpacity="0.32" strokeWidth="1.6" vectorEffect="non-scaling-stroke" strokeLinejoin="round" />
      <path d={d} fill="none" stroke="currentColor" strokeWidth="2" vectorEffect="non-scaling-stroke" strokeLinejoin="round" clipPath={`url(#${id})`} />
    </svg>
  );
}

/** Decodes the note once for its trace and true length (Chrome's recorded webm reports duration = Infinity). */
async function analyse(url: string): Promise<{ peaks: number[]; duration: number }> {
  const buf = await (await fetch(url, { credentials: "include" })).arrayBuffer();
  const ctx = new AudioContext();
  try {
    const audio = await ctx.decodeAudioData(buf);
    const ch = audio.getChannelData(0);
    const step = Math.max(1, Math.floor(ch.length / N));
    const rms = Array.from({ length: N }, (_, i) => {
      let s = 0;
      for (let j = i * step; j < Math.min(ch.length, (i + 1) * step); j++) s += ch[j] * ch[j];
      return Math.sqrt(s / step);
    });
    const max = Math.max(...rms, 1e-4);
    return { peaks: rms.map((r) => r / max), duration: audio.duration };
  } finally {
    void ctx.close();
  }
}

export function VoicePlayer({ src, mine, large }: { src: string; mine: boolean; large: boolean }) {
  const audio = useRef<HTMLAudioElement>(null);
  const [peaks, setPeaks] = useState<number[]>(() => Array(N).fill(0.08));
  const [duration, setDuration] = useState(NaN);
  const [t, setT] = useState(0);
  const [playing, setPlaying] = useState(false);

  useEffect(() => {
    let live = true;
    analyse(src)
      .then((r) => live && (setPeaks(r.peaks), setDuration(r.duration)))
      .catch(() => {}); // undecodable here: flat trace, length from the <audio> element
    return () => {
      live = false;
    };
  }, [src]);

  const toggle = () => {
    const a = audio.current!;
    if (a.paused) void a.play();
    else a.pause();
  };

  return (
    <div className={`flex items-center gap-3 ${large ? "min-w-[15rem] sm:min-w-[19rem]" : "min-w-[13rem] sm:min-w-[16rem]"}`}>
      <audio
        ref={audio}
        src={src}
        preload="metadata"
        onLoadedMetadata={(e) => Number.isFinite(e.currentTarget.duration) && setDuration((d) => (Number.isFinite(d) ? d : e.currentTarget.duration))}
        onTimeUpdate={(e) => setT(e.currentTarget.currentTime)}
        onPlay={() => setPlaying(true)}
        onPause={() => setPlaying(false)}
        onEnded={() => (setPlaying(false), setT(0))}
      />
      <button
        type="button"
        onClick={toggle}
        aria-label={playing ? "Pause voice message" : "Play voice message"}
        className={`grid shrink-0 place-items-center rounded-full transition-colors ${large ? "size-12" : "size-10"} ${mine ? "bg-primary-foreground text-primary hover:bg-primary-foreground/90" : "bg-primary text-primary-foreground hover:bg-primary/85"}`}
      >
        {playing ? <Pause className="size-5" fill="currentColor" /> : <Play className="size-5 translate-x-px" fill="currentColor" />}
      </button>
      <div className="relative min-w-0 flex-1">
        <Trace peaks={peaks} progress={duration ? t / duration : 0} />
        {/* Native range on top of the trace: keyboard + screen reader seeking for free. */}
        <input
          type="range"
          min={0}
          max={Number.isFinite(duration) ? duration : 0}
          step={0.1}
          value={t}
          onChange={(e) => audio.current && (audio.current.currentTime = +e.target.value)}
          aria-label="Position in voice message"
          aria-valuetext={`${fmtDur(t)} of ${fmtDur(duration)}`}
          className="absolute inset-0 size-full cursor-pointer opacity-0"
        />
      </div>
      <span className={`tnum shrink-0 ${large ? "text-base" : "text-[0.8125rem]"} ${mine ? "text-primary-foreground/80" : "text-muted-foreground"}`}>
        {fmtDur(playing || t ? t : duration)}
      </span>
    </div>
  );
}

// ---- recording ----

const pick = (types: string[]) => types.find((t) => typeof MediaRecorder !== "undefined" && MediaRecorder.isTypeSupported(t)) ?? "";
const ext = (type: string) => (type.includes("mp4") ? (type.startsWith("audio") ? "m4a" : "mp4") : type.includes("ogg") ? "ogg" : "webm");

/** getUserMedia only exists on https or localhost. On plain http (LAN laptop) the caller falls back to the phone's own recorder. */
export const canRecord = () => typeof navigator !== "undefined" && !!navigator.mediaDevices?.getUserMedia && typeof MediaRecorder !== "undefined";

function mediaError(e: unknown, what: "microphone" | "camera") {
  const name = (e as DOMException)?.name;
  if (name === "NotAllowedError") return `The ${what} is blocked. Allow it from the icon in the address bar, then try again.`;
  if (name === "NotFoundError") return `No ${what} found on this device.`;
  return `Could not start the ${what}. Close other apps using it and try again.`;
}

const VOICE_MAX_S = 300;

/** Inline recorder that replaces the composer: live trace of the voice, a timer, Cancel and Send. */
export function VoiceRecorder({ onDone, onCancel, large }: { onDone: (f: File) => void; onCancel: () => void; large: boolean }) {
  const [levels, setLevels] = useState<number[]>(() => Array(N).fill(0));
  const [secs, setSecs] = useState(0);
  const rec = useRef<MediaRecorder | null>(null);
  const send = useRef(false);

  useEffect(() => {
    let stream: MediaStream | undefined, ctx: AudioContext | undefined, raf = 0, timer = 0, gone = false;
    navigator.mediaDevices
      .getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true } })
      .then((s) => {
        if (gone) return s.getTracks().forEach((t) => t.stop());
        stream = s;
        const type = pick(["audio/webm;codecs=opus", "audio/mp4", "audio/ogg;codecs=opus", "audio/webm"]);
        const r = new MediaRecorder(s, type ? { mimeType: type } : undefined);
        const chunks: Blob[] = [];
        r.ondataavailable = (e) => e.data.size && chunks.push(e.data);
        r.onstop = () => {
          s.getTracks().forEach((t) => t.stop());
          const t = (r.mimeType || "audio/webm").split(";")[0];
          if (send.current) onDone(new File(chunks, `voice-message.${ext(t)}`, { type: t }));
        };
        r.start(250);
        rec.current = r;
        const t0 = Date.now();
        timer = window.setInterval(() => {
          const el = (Date.now() - t0) / 1000;
          setSecs(el);
          if (el >= VOICE_MAX_S) stop(true);
        }, 250);
        ctx = new AudioContext();
        const an = ctx.createAnalyser();
        an.fftSize = 512;
        ctx.createMediaStreamSource(s).connect(an);
        const data = new Uint8Array(an.fftSize);
        let last = 0;
        const tick = (now: number) => {
          raf = requestAnimationFrame(tick);
          if (now - last < 70) return;
          last = now;
          an.getByteTimeDomainData(data);
          let peak = 0;
          for (const v of data) peak = Math.max(peak, Math.abs(v - 128) / 128);
          setLevels((l) => [...l.slice(1), Math.min(1, peak * 2.2)]);
        };
        raf = requestAnimationFrame(tick);
      })
      .catch((e) => {
        toast.error(mediaError(e, "microphone"));
        onCancel();
      });
    return () => {
      gone = true;
      cancelAnimationFrame(raf);
      clearInterval(timer);
      void ctx?.close();
      if (rec.current?.state === "recording") rec.current.stop();
      stream?.getTracks().forEach((t) => t.stop());
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps -- start once per mount
  }, []);

  function stop(andSend: boolean) {
    send.current = andSend;
    if (rec.current?.state === "recording") rec.current.stop();
    if (!andSend) onCancel();
  }

  return (
    <div className="flex items-center gap-3" role="group" aria-label="Recording voice message">
      <Button type="button" variant="ghost" size={large ? "xl" : "lg"} onClick={() => stop(false)} aria-label="Cancel recording" className="px-3">
        <X /> <span className="max-sm:hidden">Cancel</span>
      </Button>
      <div className="flex min-w-[7rem] flex-1 items-center gap-3 rounded-xl bg-accent px-3 py-1.5 text-primary sm:px-4">
        <span className="relative flex size-2.5 shrink-0" aria-hidden="true">
          <span className="absolute inset-0 rounded-full bg-madder motion-safe:animate-ping" />
          <span className="relative size-2.5 rounded-full bg-madder" />
        </span>
        <Trace peaks={levels} className="min-w-0 flex-1" />
        <span className={`tnum shrink-0 ${large ? "text-lg" : "text-sm"}`} aria-live="off">
          {fmtDur(secs)}
        </span>
      </div>
      <Button type="button" size={large ? "xl" : "lg"} onClick={() => stop(true)} disabled={secs < 0.5}>
        <Send /> Send
      </Button>
    </div>
  );
}

const VIDEO_MAX_S = 120;

/** Video note: live preview, record, review, then send or record again. */
export function VideoRecorder({ open, onOpenChange, onDone }: { open: boolean; onOpenChange: (o: boolean) => void; onDone: (f: File) => void }) {
  const live = useRef<HTMLVideoElement>(null);
  const stream = useRef<MediaStream | null>(null);
  const rec = useRef<MediaRecorder | null>(null);
  const [phase, setPhase] = useState<"starting" | "ready" | "recording" | "review">("starting");
  const [secs, setSecs] = useState(0);
  const [take, setTake] = useState<{ file: File; url: string } | null>(null);

  useEffect(() => {
    if (!open) return;
    let gone = false;
    navigator.mediaDevices
      .getUserMedia({ video: { facingMode: "user", width: { ideal: 1280 }, height: { ideal: 720 } }, audio: true })
      .then((s) => {
        if (gone) return s.getTracks().forEach((t) => t.stop());
        stream.current = s;
        if (live.current) live.current.srcObject = s;
        setPhase("ready");
      })
      .catch((e) => {
        toast.error(mediaError(e, "camera"));
        onOpenChange(false);
      });
    return () => {
      gone = true;
      if (rec.current?.state === "recording") rec.current.stop();
      stream.current?.getTracks().forEach((t) => t.stop());
      stream.current = null;
      setTake((t) => (t && URL.revokeObjectURL(t.url), null));
      setSecs(0);
      setPhase("starting");
    };
  }, [open, onOpenChange]);

  useEffect(() => {
    if (phase !== "recording") return;
    const t0 = Date.now();
    const id = window.setInterval(() => {
      const el = (Date.now() - t0) / 1000;
      setSecs(el);
      if (el >= VIDEO_MAX_S) rec.current?.stop();
    }, 250);
    return () => clearInterval(id);
  }, [phase]);

  // The live <video> remounts when coming back from review; give it the stream again.
  useEffect(() => {
    if (phase !== "review" && live.current && stream.current) live.current.srcObject = stream.current;
  }, [phase]);

  function start() {
    const s = stream.current!;
    const type = pick(["video/webm;codecs=vp9,opus", "video/webm;codecs=vp8,opus", "video/mp4", "video/webm"]);
    const r = new MediaRecorder(s, { ...(type ? { mimeType: type } : {}), videoBitsPerSecond: 1_500_000 });
    const chunks: Blob[] = [];
    r.ondataavailable = (e) => e.data.size && chunks.push(e.data);
    r.onstop = () => {
      const t = (r.mimeType || "video/webm").split(";")[0];
      const file = new File(chunks, `video-message.${ext(t)}`, { type: t });
      setTake({ file, url: URL.createObjectURL(file) });
      setPhase("review");
    };
    r.start(500);
    rec.current = r;
    setSecs(0);
    setPhase("recording");
  }

  function retake() {
    setTake((t) => (t && URL.revokeObjectURL(t.url), null));
    setPhase("ready");
  }

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="gap-5 sm:max-w-xl">
        <div>
          <DialogTitle className="font-display text-2xl font-normal">Video message</DialogTitle>
          <DialogDescription className="mt-1">
            {phase === "review" ? "Watch it back, then send it or record again." : `Up to ${VIDEO_MAX_S / 60} minutes. Show the movement the way you do it at home.`}
          </DialogDescription>
        </div>
        <div className="relative aspect-video overflow-hidden rounded-xl bg-rail">
          {phase === "review" && take ? (
            // key: separate elements. Reusing the live one keeps its srcObject (camera), which wins over src.
            <video key="review" src={take.url} controls playsInline autoPlay className="size-full object-contain" />
          ) : (
            <video key="live" ref={live} muted playsInline autoPlay className="size-full -scale-x-100 object-cover" aria-label="Camera preview" />
          )}
          {phase === "recording" && (
            <span className="tnum absolute top-3 left-3 flex items-center gap-2 rounded-full bg-rail/80 px-3 py-1 text-sm text-rail-foreground">
              <span className="size-2 rounded-full bg-madder motion-safe:animate-pulse" aria-hidden="true" />
              {fmtDur(secs)} / {fmtDur(VIDEO_MAX_S)}
            </span>
          )}
          {phase === "starting" && <p className="absolute inset-0 grid place-items-center text-rail-muted">Starting camera...</p>}
        </div>
        <div className="flex flex-wrap justify-end gap-2">
          {phase === "review" ? (
            <>
              <Button type="button" variant="outline" size="xl" onClick={retake}>
                <RotateCcw /> Record again
              </Button>
              <Button type="button" size="xl" onClick={() => take && (onDone(take.file), onOpenChange(false))}>
                <Send /> Send video
              </Button>
            </>
          ) : phase === "recording" ? (
            <Button type="button" size="xl" variant="destructive" onClick={() => rec.current?.stop()}>
              <Square fill="currentColor" /> Stop recording
            </Button>
          ) : (
            <Button type="button" size="xl" onClick={start} disabled={phase !== "ready"}>
              <Video /> Start recording
            </Button>
          )}
        </div>
      </DialogContent>
    </Dialog>
  );
}
