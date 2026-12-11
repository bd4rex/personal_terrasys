-- A lost HTTP response can be retried without appending the same tracks again.
-- The receipt and tracks share one transaction. No file contents are retained.
-- Keep this independent of app. Pre-009 dumps drop and recreate that schema
-- and cannot remove a table which did not exist when the dump was taken.
CREATE TABLE IF NOT EXISTS public.terrasys_gpx_import_receipts (
  request_id text PRIMARY KEY,
  content_sha256 text NOT NULL,
  track_ids text[] NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS terrasys_gpx_import_receipts_created_idx
  ON public.terrasys_gpx_import_receipts (created_at);

-- A pre-009 restore replays this migration but leaves the newer public table
-- in place. Never return a receipt for tracks absent from the restored snapshot.
DELETE FROM public.terrasys_gpx_import_receipts AS receipt
WHERE EXISTS (
  SELECT 1 FROM unnest(receipt.track_ids) AS imported(id)
  WHERE NOT EXISTS (SELECT 1 FROM app.tracks WHERE id = imported.id)
);
