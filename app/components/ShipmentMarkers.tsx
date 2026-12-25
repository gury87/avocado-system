"use client";
import { useEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { MessageSquareText } from "lucide-react";

export function WindfallBadge({ value }: { value?: boolean }) {
  return value ? <span data-windfall className="inline-block rounded bg-orange-100 px-1 text-xs font-semibold text-orange-900">נשר</span> : null;
}
function NoteDialog({ note, onClose }: { note: string; onClose: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const element = dialog.current;
    element?.showModal();
    return () => element?.close();
  }, []);
  return <dialog ref={dialog} dir="rtl" aria-label="הערת שיווק" onClose={onClose} onCancel={onClose}
    style={{ width: "calc(100vw - 2rem)" }} className="fixed inset-0 m-auto max-h-[80dvh] max-w-md overflow-auto rounded-xl bg-white p-5 text-zinc-900 backdrop:bg-black/40">
    <h3 className="font-semibold">הערת שיווק</h3>
    <p className="my-4 whitespace-pre-wrap break-words [overflow-wrap:anywhere]">{note}</p>
    <button type="button" onClick={onClose} className="min-h-11 rounded-lg border px-4">סגירת הערה</button>
  </dialog>;
}
export default function ShipmentMarkers({ is_windfall, shipment_note, compact = false }: { is_windfall?: boolean; shipment_note?: string; compact?: boolean }) {
  const [open, setOpen] = useState(false);
  return <span className={`inline-flex items-center gap-1 align-middle ${compact ? "w-full justify-center" : ""}`}>
    <WindfallBadge value={is_windfall} />
    {!!shipment_note?.trim() && <button type="button" aria-label="הצג הערת שיווק" title="הערת שיווק" className={`inline-flex shrink-0 items-center justify-center rounded text-blue-800 ${compact ? "h-6 w-full" : "h-11 w-7"}`} onClick={event => { event.preventDefault(); event.stopPropagation(); setOpen(true); }}><MessageSquareText size={compact ? 14 : 16} aria-hidden="true" /></button>}
    {open && shipment_note && createPortal(<NoteDialog note={shipment_note} onClose={() => setOpen(false)} />, document.body)}
  </span>;
}
export function FruitFilter({ value, onChange, className = "" }: { value: string; onChange: (value: string) => void; className?: string }) {
  return <label className={`block min-w-0 text-sm ${className}`}>סוג פרי<select value={value} onChange={event => onChange(event.target.value)} className="mt-1 min-h-11 w-full rounded-lg border border-zinc-300 bg-white p-2 text-base"><option value="">הכול</option><option value="regular">רגיל</option><option value="windfall">נשר</option></select></label>;
}
