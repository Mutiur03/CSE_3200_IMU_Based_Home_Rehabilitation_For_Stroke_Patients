"use client";
// One live thread between a patient and their doctor, used by both sides. Messages, read receipts ("Seen") and the
// "is writing" hint arrive over WS /ws/watch/{patientId}; sends are optimistic. Attachments: voice note, video note, any file.
import { useEffect, useEffectEvent, useLayoutEffect, useRef, useState } from "react";
import { ArrowDown, Download, FileText, Mic, Paperclip, RotateCcw, SendHorizontal, Video, X } from "lucide-react";
import { toast } from "sonner";
import { watchUrl } from "@/components/live-sync";
import { Button } from "@/components/ui/button";
import { api, unwrap, type Schemas } from "@/lib/api";
import { VideoRecorder, VoicePlayer, VoiceRecorder, canRecord } from "./media";

type Msg = Schemas["MessageOut"];
type Pending = { key: string; body: string; file?: File; progress?: number; error?: string; at: string };

const MAX_MB = 100; // keep equal to the server's UPLOAD_MAX_MB
const fileUrl = (pid: number, id: number, download = false) => `/api/patients/${pid}/messages/${id}/file${download ? "?download=1" : ""}`;
const timeF = new Intl.DateTimeFormat(undefined, { timeStyle: "short" });
const dayF = new Intl.DateTimeFormat(undefined, { weekday: "long", month: "long", day: "numeric" });
const keyOf = () => `${Date.now()}-${Math.random().toString(36).slice(2)}`; // crypto.randomUUID is missing on plain-http LAN

function dayLabel(iso: string) {
  const d = new Date(iso), today = new Date();
  const days = Math.round((new Date(today.toDateString()).getTime() - new Date(d.toDateString()).getTime()) / 86_400_000);
  return days === 0 ? "Today" : days === 1 ? "Yesterday" : dayF.format(d);
}

function fmtSize(b?: number | null) {
  if (!b) return "";
  return b < 1024 ? `${b} B` : b < 1024 ** 2 ? `${Math.round(b / 1024)} KB` : `${(b / 1024 ** 2).toFixed(1)} MB`;
}

/** Union by id, oldest first. A stale copy never un-reads a message. */
function merge(cur: Msg[], add: Msg[]) {
  const m = new Map(cur.map((x) => [x.id, x]));
  for (const x of add) m.set(x.id, { ...x, read_at: x.read_at ?? m.get(x.id)?.read_at ?? null });
  return [...m.values()].sort((a, b) => a.created_at.localeCompare(b.created_at) || a.id - b.id);
}

/** XHR, not fetch: fetch cannot report upload progress, and a video note can take a while on home Wi-Fi. */
function upload(pid: number, file: File, onProgress: (p: number) => void): Promise<Msg> {
  return new Promise((resolve, reject) => {
    const x = new XMLHttpRequest();
    x.open("POST", `/api/patients/${pid}/messages/file?${new URLSearchParams({ name: file.name || "file" })}`);
    x.withCredentials = true;
    x.setRequestHeader("Content-Type", file.type || "application/octet-stream");
    x.upload.onprogress = (e) => e.lengthComputable && onProgress(e.loaded / e.total);
    x.onload = () => {
      if (x.status === 201) return resolve(JSON.parse(x.responseText));
      let detail = `Upload failed (HTTP ${x.status}).`;
      try {
        const d = JSON.parse(x.responseText).detail;
        if (typeof d === "string") detail = d.charAt(0).toUpperCase() + d.slice(1) + ".";
      } catch {}
      reject(new Error(detail));
    };
    x.onerror = () => reject(new Error("No connection. Check the Wi-Fi and try again."));
    x.send(file);
  });
}

function Attachment({ m, pid, mine, large }: { m: Msg; pid: number; mine: boolean; large: boolean }) {
  const t = m.file_type ?? "", url = fileUrl(pid, m.id);
  if (t.startsWith("audio/")) return <VoicePlayer src={url} mine={mine} large={large} />;
  if (t.startsWith("video/"))
    return <video src={url} controls playsInline preload="metadata" className="max-h-[22rem] w-full rounded-xl bg-rail" aria-label={m.file_name ?? "Video message"} />;
  if (/^image\/(png|jpeg|gif|webp)$/.test(t))
    return (
      <a href={url} target="_blank" rel="noopener noreferrer" className="block">
        {/* eslint-disable-next-line @next/next/no-img-element -- auth-cookie file, not a static asset */}
        <img src={url} alt={m.file_name ?? "Image"} loading="lazy" className="max-h-80 rounded-xl object-contain" />
      </a>
    );
  return (
    <a
      href={fileUrl(pid, m.id, true)}
      download={m.file_name ?? true}
      className={`flex min-w-[14rem] items-center gap-3 rounded-xl px-3 py-2.5 transition-colors ${mine ? "bg-primary-foreground/12 hover:bg-primary-foreground/20" : "bg-muted hover:bg-secondary"}`}
    >
      <FileText className="size-7 shrink-0 opacity-80" strokeWidth={1.5} />
      <span className="min-w-0 flex-1">
        <span className="block truncate font-medium">{m.file_name}</span>
        <span className={`block text-[0.8125rem] ${mine ? "text-primary-foreground/75" : "text-muted-foreground"}`}>{fmtSize(m.file_size)}</span>
      </span>
      <Download className="size-5 shrink-0" aria-label="Download" />
    </a>
  );
}

export function Thread({ patientId, side, initial, otherName }: { patientId: number; side: "patient" | "doctor"; initial: Msg[]; otherName: string }) {
  const large = side === "patient";
  const fromOther = (uid: number) => (side === "patient" ? uid !== patientId : uid === patientId);

  const [msgs, setMsgs] = useState(initial);
  const [pending, setPending] = useState<Pending[]>([]);
  const [text, setText] = useState("");
  const [typing, setTyping] = useState<string | null>(null);
  const [recording, setRecording] = useState(false);
  const [videoOpen, setVideoOpen] = useState(false);
  const [drag, setDrag] = useState(false);
  const [below, setBelow] = useState(0); // new messages arrived while scrolled up
  // Where the "New messages" line goes: first message from the other side that was unread when the page opened.
  const [firstNew] = useState(() => initial.find((m) => fromOther(m.from_user) && !m.read_at)?.id ?? null);

  const list = useRef<HTMLDivElement>(null);
  const inner = useRef<HTMLOListElement>(null);
  const box = useRef<HTMLTextAreaElement>(null);
  const ws = useRef<WebSocket | null>(null);
  const stick = useRef(true);
  const lastTyping = useRef(0);
  const files = useRef<HTMLInputElement>(null);
  const capAudio = useRef<HTMLInputElement>(null);
  const capVideo = useRef<HTMLInputElement>(null);

  // A server re-render (router.refresh elsewhere on the page) hands in a fresh list: fold it in.
  const [given, setGiven] = useState(initial);
  if (given !== initial) {
    setGiven(initial);
    setMsgs((cur) => merge(cur, initial));
  }

  /** Coming back to the tab: tell the other side we've now seen what arrived meanwhile. (Opening the page already marks via the GET.) */
  const markRead = useEffectEvent(() => {
    if (document.visibilityState !== "visible" || !msgs.some((m) => fromOther(m.from_user) && !m.read_at)) return;
    const now = new Date().toISOString();
    setMsgs((cur) => cur.map((m) => (fromOther(m.from_user) && !m.read_at ? { ...m, read_at: now } : m)));
    void api.POST("/api/patients/{patient_id}/messages/read", { params: { path: { patient_id: patientId } } });
  });

  const quiet = useRef<ReturnType<typeof setTimeout>>(undefined);
  const onEvent = useEffectEvent((ev: { type: string; message: Msg; by: number; at: string; user: number; name: string }) => {
    if (ev.type === "message") {
      const theirs = fromOther(ev.message.from_user), seen = theirs && document.visibilityState === "visible";
      setMsgs((c) => merge(c, [seen ? { ...ev.message, read_at: new Date().toISOString() } : ev.message]));
      if (theirs) setTyping(null);
      if (seen) void api.POST("/api/patients/{patient_id}/messages/read", { params: { path: { patient_id: patientId } } });
    } else if (ev.type === "read" && fromOther(ev.by)) {
      setMsgs((c) => c.map((m) => (!fromOther(m.from_user) && !m.read_at ? { ...m, read_at: ev.at } : m)));
    } else if (ev.type === "typing" && fromOther(ev.user)) {
      setTyping(ev.name);
      clearTimeout(quiet.current);
      quiet.current = setTimeout(() => setTyping(null), 4000);
    }
  });

  useEffect(() => {
    let sock: WebSocket, retry: ReturnType<typeof setTimeout>;
    let closed = false, first = true;
    const connect = () => {
      sock = ws.current = new WebSocket(watchUrl(patientId));
      sock.onmessage = (e) => {
        const ev = JSON.parse(e.data);
        if (ev.type !== "hello") return onEvent(ev);
        if (!first) // reconnected: catch up on anything sent while we were away
          unwrap(api.GET("/api/patients/{patient_id}/messages", { params: { path: { patient_id: patientId } } })).then((d) => setMsgs((c) => merge(c, d)), () => {});
        first = false;
      };
      sock.onclose = () => {
        if (!closed) retry = setTimeout(connect, 2000);
      };
    };
    connect();
    const onVisible = () => markRead();
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      closed = true;
      clearTimeout(retry);
      sock.close();
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [patientId]);

  // Scrolling: open at the bottom; follow new messages while the reader is at the bottom, otherwise count them on a jump button.
  const count = msgs.length + pending.length;
  const prevCount = useRef(-1);
  useLayoutEffect(() => {
    const el = list.current!;
    const lastMine = pending.length > 0 || (msgs.length > 0 && !fromOther(msgs[msgs.length - 1].from_user));
    if (prevCount.current === -1 || stick.current || (count > prevCount.current && lastMine)) {
      el.scrollTop = el.scrollHeight;
      stick.current = true;
    } else if (count > prevCount.current) setBelow((b) => b + count - prevCount.current);
    prevCount.current = count;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [count]);
  // Images and videos grow after load; stay pinned to the bottom if we were there.
  useEffect(() => {
    const ro = new ResizeObserver(() => stick.current && list.current && (list.current.scrollTop = list.current.scrollHeight));
    ro.observe(inner.current!);
    return () => ro.disconnect();
  }, []);
  const onScroll = () => {
    const el = list.current!;
    stick.current = el.scrollHeight - el.scrollTop - el.clientHeight < 96;
    if (stick.current) setBelow(0);
  };
  const toBottom = () => {
    const reduce = matchMedia("(prefers-reduced-motion: reduce)").matches;
    list.current!.scrollTo({ top: list.current!.scrollHeight, behavior: reduce ? "auto" : "smooth" });
  };

  function run(p: Pending) {
    setPending((ps) => [...ps.filter((x) => x.key !== p.key), { ...p, error: undefined, progress: p.file ? 0 : undefined }]);
    const job = p.file
      ? upload(patientId, p.file, (pr) => setPending((ps) => ps.map((x) => (x.key === p.key ? { ...x, progress: pr } : x))))
      : unwrap(api.POST("/api/patients/{patient_id}/messages", { params: { path: { patient_id: patientId } }, body: { body: p.body } }));
    job.then(
      (m) => {
        setMsgs((c) => merge(c, [m]));
        setPending((ps) => ps.filter((x) => x.key !== p.key));
      },
      (e: Error) => setPending((ps) => ps.map((x) => (x.key === p.key ? { ...x, error: e.message.startsWith("HTTP") ? "Not sent." : e.message } : x))),
    );
  }

  function sendText() {
    const body = text.trim();
    if (!body) return;
    if (body.length > 2000) return toast.error("That message is too long. Keep it under 2000 characters, or send it in parts.");
    setText("");
    run({ key: keyOf(), body, at: new Date().toISOString() });
    box.current?.focus();
  }

  function sendFiles(list: FileList | File[] | null) {
    for (const file of Array.from(list ?? [])) {
      if (file.size > MAX_MB * 1024 * 1024) toast.error(`${file.name} is larger than ${MAX_MB} MB and can't be sent.`);
      else run({ key: keyOf(), body: "", file, at: new Date().toISOString() });
    }
  }

  function onType(v: string) {
    setText(v);
    const now = Date.now();
    if (v && now - lastTyping.current > 2500 && ws.current?.readyState === WebSocket.OPEN) {
      lastTyping.current = now;
      ws.current.send("typing");
    }
  }

  const startVoice = () => (canRecord() ? setRecording(true) : capAudio.current?.click());
  const startVideo = () => (canRecord() ? setVideoOpen(true) : capVideo.current?.click());
  const pickFiles = () => files.current?.click();
  const picked = (e: React.ChangeEvent<HTMLInputElement>) => {
    sendFiles(e.target.files);
    e.target.value = "";
  };

  // ---- render ----
  type Row = { kind: "msg"; m: Msg } | { kind: "pending"; p: Pending };
  const rows: Row[] = [...msgs.map((m) => ({ kind: "msg" as const, m })), ...pending.map((p) => ({ kind: "pending" as const, p }))];
  const lastMineId = [...msgs].reverse().find((m) => !fromOther(m.from_user))?.id;
  const txt = large ? "text-lg" : "text-[0.9375rem]";
  const meta = large ? "text-sm" : "text-xs";

  return (
    <section
      aria-label={`Conversation with ${otherName}`}
      className="relative flex h-[min(78dvh,54rem)] min-h-[26rem] flex-col overflow-hidden rounded-2xl border border-border bg-background"
      onDragOver={(e) => {
        if (!e.dataTransfer.types.includes("Files")) return;
        e.preventDefault();
        setDrag(true);
      }}
      onDragLeave={(e) => {
        if (e.currentTarget === e.target) setDrag(false);
      }}
      onDrop={(e) => {
        e.preventDefault();
        setDrag(false);
        sendFiles(e.dataTransfer.files);
      }}
    >
      <div ref={list} onScroll={onScroll} className="min-h-0 flex-1 overflow-y-auto overscroll-contain px-3 py-5 sm:px-6">
        <ol ref={inner} role="log" aria-label="Messages" className="mx-auto flex max-w-3xl flex-col">
          {rows.length === 0 && (
            <li className="m-auto max-w-sm py-16 text-center text-muted-foreground">
              <p className={`font-display text-foreground ${large ? "text-2xl" : "text-xl"}`}>No messages yet</p>
              <p className="mt-2">
                {side === "patient"
                  ? "Write to your doctor, or send a voice or video message. You can show how a movement feels or looks."
                  : `Start the conversation with ${otherName}. Voice and video notes work well for showing a movement.`}
              </p>
            </li>
          )}
          {rows.map((r, i) => {
            const at = r.kind === "msg" ? r.m.created_at : r.p.at;
            const prev = rows[i - 1];
            const prevAt = prev && (prev.kind === "msg" ? prev.m.created_at : prev.p.at);
            const newDay = !prevAt || dayLabel(prevAt) !== dayLabel(at);
            const mine = r.kind === "pending" || !fromOther(r.m.from_user);
            const prevMine = prev && (prev.kind === "pending" || !fromOther(prev.m.from_user));
            const grouped = !newDay && prev && prevMine === mine && new Date(at).getTime() - new Date(prevAt!).getTime() < 10 * 60_000;
            const m = r.kind === "msg" ? r.m : null;
            const p = r.kind === "pending" ? r.p : null;
            const hasFile = m ? !!m.file_type : !!p?.file;
            const media = m ? /^(audio|video|image)\//.test(m.file_type ?? "") : false;
            const body = m ? m.body : p!.body;
            return (
              <li key={m ? m.id : p!.key} className="contents">
                {newDay && (
                  <p className={`mt-6 mb-2 text-center first:mt-0 ${meta} text-muted-foreground`}>
                    <span className="rounded-full bg-secondary px-3 py-1">{dayLabel(at)}</span>
                  </p>
                )}
                {m && m.id === firstNew && (
                  <p className={`mt-5 flex items-center gap-3 ${meta} text-brass-ink`}>
                    <span className="h-px flex-1 bg-brass/60" />
                    New messages
                    <span className="h-px flex-1 bg-brass/60" />
                  </p>
                )}
                <div className={`flex flex-col ${mine ? "items-end" : "items-start"} ${grouped ? "mt-1" : "mt-4"}`}>
                  {!mine && !grouped && <p className={`mb-1 px-1 ${meta} font-medium text-muted-foreground`}>{m!.from_name}</p>}
                  <div
                    className={`max-w-[88%] rounded-2xl sm:max-w-[78%] ${txt} ${mine ? "bg-primary text-primary-foreground" : "border border-border bg-card"} ${
                      mine ? (grouped ? "" : "rounded-tr-md") : grouped ? "" : "rounded-tl-md"
                    } ${media ? "p-1.5" : hasFile ? "p-2" : "px-4 py-2.5"} ${p && !p.error ? "opacity-75" : ""}`}
                  >
                    {m?.file_type && (
                      <div className={media && m.file_type.startsWith("audio/") ? "px-2 py-1.5" : ""}>
                        <Attachment m={m} pid={patientId} mine={mine} large={large} />
                      </div>
                    )}
                    {p?.file && (
                      <div className="min-w-[13rem] px-2 py-1.5">
                        <p className="truncate">{p.file.type.startsWith("audio/") ? "Voice message" : p.file.type.startsWith("video/") ? "Video message" : p.file.name}</p>
                        <div className="mt-2 h-1 overflow-hidden rounded-full bg-primary-foreground/25" aria-hidden="true">
                          <div className="h-full bg-primary-foreground transition-[width] duration-200" style={{ width: `${Math.round((p.progress ?? 0) * 100)}%` }} />
                        </div>
                      </div>
                    )}
                    {body && <p className={`break-words whitespace-pre-wrap ${hasFile ? "px-2.5 pt-1.5 pb-1" : ""}`}>{body}</p>}
                  </div>
                  <p className={`mt-1 flex items-center gap-2 px-1 ${meta} text-muted-foreground`}>
                    {p ? (
                      p.error ? (
                        <>
                          <span className="text-destructive">{p.error}</span>
                          <button type="button" onClick={() => run(p)} className="inline-flex items-center gap-1 font-medium text-foreground underline-offset-4 hover:underline">
                            <RotateCcw className="size-3.5" /> Try again
                          </button>
                          <button type="button" onClick={() => setPending((ps) => ps.filter((x) => x.key !== p.key))} className="inline-flex items-center gap-1 underline-offset-4 hover:underline">
                            <X className="size-3.5" /> Remove
                          </button>
                        </>
                      ) : (
                        <span aria-live="polite">{p.file ? `Sending ${Math.round((p.progress ?? 0) * 100)}%` : "Sending..."}</span>
                      )
                    ) : (
                      <>
                        <time dateTime={m!.created_at} className="tnum">{timeF.format(new Date(m!.created_at))}</time>
                        {mine && m!.id === lastMineId && <span>{m!.read_at ? "Seen" : "Sent"}</span>}
                      </>
                    )}
                  </p>
                </div>
              </li>
            );
          })}
        </ol>
      </div>

      {below > 0 && (
        <button
          type="button"
          onClick={toBottom}
          className={`absolute left-1/2 z-10 inline-flex -translate-x-1/2 items-center gap-2 rounded-full bg-foreground px-4 py-2 text-background shadow-lg ${meta} ${large ? "bottom-48" : "bottom-36"}`}
        >
          <ArrowDown className="size-4" /> {below === 1 ? "1 new message" : `${below} new messages`}
        </button>
      )}

      <div className="border-t border-border bg-card px-3 pt-2 pb-3 sm:px-5">
        <p className={`h-6 px-1 ${meta} text-muted-foreground`} aria-hidden={!typing}>
          {typing && `${typing} is writing...`}
        </p>
        {recording ? (
          <VoiceRecorder large={large} onCancel={() => setRecording(false)} onDone={(f) => (setRecording(false), sendFiles([f]))} />
        ) : (
          <form
            onSubmit={(e) => {
              e.preventDefault();
              sendText();
            }}
          >
            <div className="flex items-end gap-2">
              <label htmlFor={`msg-${side}`} className="sr-only">
                Message to {otherName}
              </label>
              <textarea
                id={`msg-${side}`}
                ref={box}
                rows={1}
                value={text}
                onChange={(e) => onType(e.target.value)}
                onPaste={(e) => {
                  if (!e.clipboardData.files.length) return;
                  e.preventDefault();
                  sendFiles(e.clipboardData.files);
                }}
                onKeyDown={(e) => {
                  // Doctor: Enter sends. Patient: Enter is a new line, the Send button sends (no accidental sends with an unsteady hand).
                  if (side !== "doctor" || e.key !== "Enter" || e.shiftKey || e.nativeEvent.isComposing) return;
                  e.preventDefault();
                  sendText();
                }}
                placeholder={side === "patient" ? "Write a message" : `Message ${otherName}`}
                className={`field-sizing-content max-h-44 flex-1 resize-none rounded-xl border border-input bg-background px-4 outline-none placeholder:text-muted-foreground focus-visible:border-ring focus-visible:ring-3 focus-visible:ring-ring/30 ${large ? "min-h-14 py-3.5 text-lg" : "min-h-11 py-2.5"}`}
              />
              <Button type="submit" size={large ? "xl" : "lg"} disabled={!text.trim()} aria-label="Send message" className={large ? "px-5" : ""}>
                <SendHorizontal />
                <span className={large ? "max-sm:sr-only" : "sr-only"}>Send</span>
              </Button>
            </div>
            <div className="mt-2 flex flex-wrap gap-1">
              <Button type="button" variant="ghost" size={large ? "lg" : "sm"} className="text-muted-foreground hover:text-foreground" onClick={startVoice}>
                <Mic /> Voice message
              </Button>
              <Button type="button" variant="ghost" size={large ? "lg" : "sm"} className="text-muted-foreground hover:text-foreground" onClick={startVideo}>
                <Video /> Video message
              </Button>
              <Button type="button" variant="ghost" size={large ? "lg" : "sm"} className="text-muted-foreground hover:text-foreground" onClick={pickFiles}>
                <Paperclip /> Send a file
              </Button>
            </div>
          </form>
        )}
        <input ref={files} type="file" multiple hidden onChange={picked} />
        {/* Plain-http fallbacks (no getUserMedia): phones open their own recorder. */}
        <input ref={capAudio} type="file" accept="audio/*" capture hidden onChange={picked} />
        <input ref={capVideo} type="file" accept="video/*" capture="user" hidden onChange={picked} />
      </div>

      <VideoRecorder open={videoOpen} onOpenChange={setVideoOpen} onDone={(f) => sendFiles([f])} />

      {drag && (
        <div className="pointer-events-none absolute inset-2 z-20 grid place-items-center rounded-xl border-2 border-dashed border-primary bg-accent/90">
          <p className={`font-display text-primary ${large ? "text-2xl" : "text-xl"}`}>Drop to send to {otherName}</p>
        </div>
      )}
    </section>
  );
}
