"use client";
// Arc dropdown: Base UI Select (keyboard, typeahead, screen reader roles) with our own trigger and list.
// Values are strings; "" is a real option (e.g. "None yet"), not "nothing chosen".
import { Select } from "@base-ui/react/select";
import { Check, ChevronDown } from "lucide-react";

export type Option = { value: string; label: string };

export function Dropdown({
  id,
  value,
  onChange,
  options,
  disabled,
  size = "md",
  className = "w-full",
  "aria-label": ariaLabel,
  "aria-invalid": ariaInvalid,
}: {
  id?: string;
  value: string;
  onChange: (v: string) => void;
  options: Option[];
  disabled?: boolean;
  size?: "md" | "lg";
  className?: string;
  "aria-label"?: string;
  "aria-invalid"?: boolean;
}) {
  return (
    <Select.Root items={options} value={value} onValueChange={(v) => onChange((v as string | null) ?? "")} disabled={disabled}>
      <Select.Trigger
        id={id}
        aria-label={ariaLabel}
        aria-invalid={ariaInvalid}
        className={`group flex shrink-0 items-center justify-between gap-2 rounded-lg border border-input bg-card pr-2.5 pl-3 text-left text-sm transition-colors outline-none hover:border-foreground/30 focus-visible:border-ring focus-visible:ring-3 focus-visible:ring-ring/40 disabled:cursor-not-allowed disabled:opacity-50 aria-invalid:border-destructive data-popup-open:border-ring ${size === "lg" ? "h-11" : "h-10"} ${className}`}
      >
        <Select.Value className="truncate" />
        <Select.Icon className="shrink-0 text-muted-foreground transition-transform duration-150 group-data-popup-open:rotate-180 motion-reduce:transition-none">
          <ChevronDown className="size-4" />
        </Select.Icon>
      </Select.Trigger>
      <Select.Portal>
        <Select.Positioner sideOffset={6} align="start" alignItemWithTrigger={false} className="z-50 outline-none">
          <Select.Popup className="max-h-(--available-height) min-w-(--anchor-width) origin-(--transform-origin) overflow-y-auto rounded-xl border border-border bg-card p-1.5 text-sm shadow-[0_12px_32px_-12px_rgb(16_34_43/0.28)] transition-[opacity,transform] duration-120 data-ending-style:scale-[0.98] data-ending-style:opacity-0 data-starting-style:scale-[0.98] data-starting-style:opacity-0 motion-reduce:transition-none">
            <Select.List>
              {options.map((o) => (
                <Select.Item
                  key={o.value}
                  value={o.value}
                  className="grid h-10 cursor-default grid-cols-[1.25rem_1fr] items-center gap-2 rounded-lg pr-4 pl-2 outline-none select-none data-highlighted:bg-accent data-highlighted:text-accent-foreground data-selected:font-medium"
                >
                  <Select.ItemIndicator className="col-start-1 text-primary">
                    <Check className="size-4" strokeWidth={2.5} />
                  </Select.ItemIndicator>
                  <Select.ItemText className="col-start-2 truncate">{o.label}</Select.ItemText>
                </Select.Item>
              ))}
            </Select.List>
          </Select.Popup>
        </Select.Positioner>
      </Select.Portal>
    </Select.Root>
  );
}
