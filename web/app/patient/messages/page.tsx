import type { Metadata } from "next";
import { Thread } from "@/components/messages/thread";
import { PageHeader } from "@/components/page-header";
import { load, requireRole } from "@/lib/server-api";

export const metadata: Metadata = { title: "Messages" };

export default async function MessagesPage() {
  const { id } = await requireRole("patient");
  const msgs = await load((api) => api.GET("/api/patients/{patient_id}/messages", { params: { path: { patient_id: id } } }));
  const doctor = msgs.find((m) => m.from_user !== id)?.from_name ?? "your doctor";

  return (
    <div>
      <PageHeader title="Messages with my doctor" description="Write, or send a voice or video message. Your doctor sees it straight away." className="mb-6" />
      <Thread patientId={id} side="patient" initial={msgs} otherName={doctor} />
    </div>
  );
}
