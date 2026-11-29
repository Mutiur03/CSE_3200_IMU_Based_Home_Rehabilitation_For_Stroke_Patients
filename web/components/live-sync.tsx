"use client";
// Keeps a server-rendered page in step with changes made elsewhere (doctor edits the plan, admin binds a wristband, a session starts
// or ends in another tab or from the game). Server pushes events on WS /ws/watch/{id}; this re-runs the page's server render.
// Also refreshes on reconnect and when the tab becomes visible again, so nothing missed while offline/asleep stays stale.
import { useRouter } from "next/navigation";
import { useEffect } from "react";

const EVENTS = new Set(["session", "plan", "device"]);

export function watchUrl(patientId: number) {
  // Behind Caddy the WebSocket is same-origin; under `next dev` (port 3000, no /ws proxy) it goes straight to FastAPI on :8000.
  // NEXT_PUBLIC_WS_ORIGIN (e.g. ws://localhost:8001) overrides both, for a second local stack.
  if (process.env.NEXT_PUBLIC_WS_ORIGIN) return `${process.env.NEXT_PUBLIC_WS_ORIGIN}/ws/watch/${patientId}`;
  return `${location.protocol === "https:" ? "wss" : "ws"}://${location.port === "3000" ? `${location.hostname}:8000` : location.host}/ws/watch/${patientId}`;
}

export function LiveSync({ patientId }: { patientId: number }) {
  const router = useRouter();
  useEffect(() => {
    let ws: WebSocket | null = null;
    let retry: ReturnType<typeof setTimeout>;
    let closed = false;
    let first = true;
    const refresh = () => router.refresh();
    const connect = () => {
      ws = new WebSocket(watchUrl(patientId));
      ws.onmessage = (e) => {
        const m = JSON.parse(e.data);
        if (m.type === "hello") {
          window.dispatchEvent(new CustomEvent("arc:session", { detail: { open: !!m.session } }));
          if (!first) refresh(); // reconnected: catch up on anything missed
          first = false;
        } else if (EVENTS.has(m.type)) {
          if (m.type === "session") window.dispatchEvent(new CustomEvent("arc:session", { detail: { open: !!m.open } }));
          refresh();
        }
      };
      ws.onclose = () => {
        if (!closed) retry = setTimeout(connect, 2000);
      };
    };
    const onVisible = () => document.visibilityState === "visible" && refresh();
    connect();
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      closed = true;
      clearTimeout(retry);
      ws?.close();
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [patientId, router]);
  return null;
}
