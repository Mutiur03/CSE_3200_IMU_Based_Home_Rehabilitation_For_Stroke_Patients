"use client";
import { zodResolver } from "@hookform/resolvers/zod";
import { useMutation } from "@tanstack/react-query";
import { useRouter } from "next/navigation";
import { useState } from "react";
import { Controller, useForm, useWatch } from "react-hook-form";
import { toast } from "sonner";
import { z } from "zod";
import { FieldError } from "@/components/admin/fields";
import { Dropdown } from "@/components/ui/dropdown";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { api, unwrap, type User } from "@/lib/api";

const schema = z.object({
  role: z.enum(["patient", "doctor", "admin"]),
  name: z.string().trim().min(1, "Enter a name").max(120),
  email: z.string().trim().min(1, "Enter an email").max(254),
  password: z.string().min(8, "At least 8 characters").max(128),
  doctor_id: z.string(),
  affected_side: z.enum(["", "left", "right"]),
  onset_date: z.string(),
});
type Form = z.infer<typeof schema>;

export function CreateUserDialog({ doctors }: { doctors: User[] }) {
  const [open, setOpen] = useState(false);
  const router = useRouter();
  const { register, handleSubmit, reset, control, setError, formState: { errors } } = useForm<Form>({
    resolver: zodResolver(schema),
    defaultValues: { role: "patient", name: "", email: "", password: "", doctor_id: "", affected_side: "", onset_date: "" },
  });
  const isPatient = useWatch({ control, name: "role" }) === "patient";
  const create = useMutation({
    mutationFn: (v: Form) =>
      unwrap(
        api.POST("/api/admin/users", {
          body: {
            role: v.role,
            name: v.name,
            email: v.email,
            password: v.password,
            ...(v.role === "patient" && {
              doctor_id: v.doctor_id ? Number(v.doctor_id) : null,
              affected_side: v.affected_side || null,
              onset_date: v.onset_date || null,
            }),
          },
        }),
      ),
    onSuccess: (u) => {
      toast.success(`Created ${u.name}`);
      router.refresh();
      reset();
      setOpen(false);
    },
    onError: (e) => setError("root", { message: e.message }),
  });

  return (
    <>
      <Button onClick={() => setOpen(true)}>Create user</Button>
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogContent className="gap-5 p-6">
          <DialogHeader>
            <DialogTitle className="font-display text-2xl">Create user</DialogTitle>
            <DialogDescription>The user logs in with this email and password.</DialogDescription>
          </DialogHeader>
          <form onSubmit={handleSubmit((v) => create.mutate(v))} className="grid gap-4" noValidate>
            <div className="grid gap-4 sm:grid-cols-2">
              <div className="grid gap-1.5">
                <Label htmlFor="cu-role">Role</Label>
                <Controller control={control} name="role" render={({ field }) => <Dropdown id="cu-role" value={field.value} onChange={field.onChange} options={[{ value: "patient", label: "Patient" }, { value: "doctor", label: "Doctor" }, { value: "admin", label: "Admin" }]} />} />
              </div>
              {isPatient && (
                <div className="grid gap-1.5">
                  <Label htmlFor="cu-doc">Doctor</Label>
                  <Controller control={control} name="doctor_id" render={({ field }) => <Dropdown id="cu-doc" value={field.value} onChange={field.onChange} options={[{ value: "", label: "None yet" }, ...doctors.map((d) => ({ value: String(d.id), label: d.name }))]} />} />
                </div>
              )}
            </div>
            <div className="grid gap-1.5">
              <Label htmlFor="cu-name">Name</Label>
              <Input id="cu-name" autoComplete="off" aria-invalid={!!errors.name} aria-describedby="cu-name-err" {...register("name")} />
              <FieldError id="cu-name-err" msg={errors.name?.message} />
            </div>
            <div className="grid gap-1.5">
              <Label htmlFor="cu-email">Email</Label>
              <Input id="cu-email" type="email" autoComplete="off" aria-invalid={!!errors.email} aria-describedby="cu-email-err" {...register("email")} />
              <FieldError id="cu-email-err" msg={errors.email?.message} />
            </div>
            <div className="grid gap-1.5">
              <Label htmlFor="cu-pw">Password (8 or more characters)</Label>
              <Input id="cu-pw" type="password" autoComplete="new-password" aria-invalid={!!errors.password} aria-describedby="cu-pw-err" {...register("password")} />
              <FieldError id="cu-pw-err" msg={errors.password?.message} />
            </div>
            {isPatient && (
              <>
                <div className="grid gap-4 sm:grid-cols-2">
                  <div className="grid gap-1.5">
                    <Label htmlFor="cu-side">Affected side</Label>
                    <Controller control={control} name="affected_side" render={({ field }) => <Dropdown id="cu-side" value={field.value} onChange={field.onChange} options={[{ value: "", label: "Not set" }, { value: "left", label: "Left" }, { value: "right", label: "Right" }]} />} />
                  </div>
                  <div className="grid gap-1.5">
                    <Label htmlFor="cu-onset">Onset date</Label>
                    <Input id="cu-onset" type="date" {...register("onset_date")} />
                  </div>
                </div>
              </>
            )}
            {errors.root && <p role="alert" className="text-sm text-destructive">{errors.root.message}</p>}
            <div className="flex justify-end"><Button type="submit" disabled={create.isPending}>{create.isPending ? "Creating..." : "Create user"}</Button></div>
          </form>
        </DialogContent>
      </Dialog>
    </>
  );
}
