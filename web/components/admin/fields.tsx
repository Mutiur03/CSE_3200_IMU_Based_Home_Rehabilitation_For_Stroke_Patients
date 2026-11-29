export function FieldError({ id, msg }: { id: string; msg?: string }) {
  return msg ? <p id={id} className="text-sm text-destructive">{msg}</p> : null;
}
