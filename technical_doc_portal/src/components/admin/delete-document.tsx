"use client";

import { useRouter } from "next/navigation";
import { useState, useTransition } from "react";
import { toast } from "sonner";
import { deleteDocumentAction } from "@/server/actions/documents";
import { Dialog, DialogContent } from "@/components/ui/dialog";
import { Button } from "@/components/ui/button";
import { Field, Input } from "@/components/ui/input";

/**
 * Confirms permanent deletion by asking for the document number. Shown only to super administrators,
 * and only for documents that are not published.
 */
export function DeleteDocumentDialog({
  doc,
  onClose,
  afterDelete,
}: {
  doc: { id: string; documentNumber: string; title: string };
  onClose: () => void;
  /** Where to go once deleted (the document page itself no longer exists). Omit to refresh in place. */
  afterDelete?: string;
}) {
  const [typed, setTyped] = useState("");
  const [pending, start] = useTransition();
  const router = useRouter();
  const matches = typed.trim().toLowerCase() === doc.documentNumber.trim().toLowerCase();
  return (
    <Dialog open onOpenChange={(o) => !o && !pending && onClose()}>
      <DialogContent title="Delete document permanently" description={`${doc.documentNumber} — ${doc.title}`}>
        <p className="text-sm text-muted">
          This removes the document, every revision and its PDF files, and its entries in Latest Updates. Dealers are
          not notified. <strong className="text-foreground">This cannot be undone.</strong> The activity log keeps a
          record of the deletion.
        </p>
        <Field label={`Type ${doc.documentNumber} to confirm`} className="mt-4">
          <Input
            value={typed}
            onChange={(e) => setTyped(e.target.value)}
            autoComplete="off"
            spellCheck={false}
            placeholder={doc.documentNumber}
            data-testid="delete-confirm-input"
          />
        </Field>
        <div className="mt-5 flex justify-end gap-2">
          <Button variant="secondary" onClick={onClose} disabled={pending}>
            Cancel
          </Button>
          <Button
            variant="danger"
            disabled={pending || !matches}
            data-testid="delete-confirm-button"
            onClick={() =>
              start(async () => {
                const res = await deleteDocumentAction(doc.id, typed);
                if (res?.error) return void toast.error(res.error);
                toast.success(res?.message);
                onClose();
                if (afterDelete) router.push(afterDelete);
                else router.refresh();
              })
            }
          >
            {pending ? "Deleting…" : "Delete permanently"}
          </Button>
        </div>
      </DialogContent>
    </Dialog>
  );
}
