-- Permanent deletion of a document (super administrators only; see
-- src/server/services/revisions.ts → deleteDocumentPermanently).
--
-- The integrity rules of 0001 stay in force for every other code path. Inside a
-- transaction that has explicitly set `SET LOCAL app.document_purge = 'on'`:
--   1. published revisions of the document being purged may be deleted;
--   2. activity-log entries may lose their link to the deleted document
--      (document_id -> NULL, done by the foreign key). Nothing else in a log
--      entry can change, and log entries can still never be deleted.
-- The purge itself is always recorded in the activity log.

CREATE OR REPLACE FUNCTION nsk_guard_revision_delete() RETURNS trigger AS $$
BEGIN
  IF OLD.published_at IS NOT NULL
     AND coalesce(current_setting('app.document_purge', true), 'off') <> 'on' THEN
    RAISE EXCEPTION 'Revision % has been published and cannot be deleted', OLD.id
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN OLD;
END;
$$ LANGUAGE plpgsql;
--> statement-breakpoint
CREATE OR REPLACE FUNCTION nsk_guard_activity_log() RETURNS trigger AS $$
BEGIN
  IF TG_OP = 'UPDATE'
     AND coalesce(current_setting('app.document_purge', true), 'off') = 'on'
     AND OLD.document_id IS NOT NULL
     AND NEW.document_id IS NULL
     AND (NEW.id, NEW.user_id, NEW.action, NEW.entity_type, NEW.entity_id, NEW.description, NEW.metadata, NEW.ip, NEW.created_at)
         IS NOT DISTINCT FROM
         (OLD.id, OLD.user_id, OLD.action, OLD.entity_type, OLD.entity_id, OLD.description, OLD.metadata, OLD.ip, OLD.created_at) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'activity_logs is append-only' USING ERRCODE = 'check_violation';
END;
$$ LANGUAGE plpgsql;
