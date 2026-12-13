-- Add PathSense plausibility columns to serviceradar.horizon_bgp_events.
-- Fresh installs create these columns in 0044; ALTER covers tables created
-- earlier. Rows written before this migration have NULL in these columns.
ALTER TABLE serviceradar.horizon_bgp_events ADD COLUMN pathsense_score DOUBLE NULL;
ALTER TABLE serviceradar.horizon_bgp_events ADD COLUMN pathsense_band VARCHAR(32) NULL;
ALTER TABLE serviceradar.horizon_bgp_events ADD COLUMN pathsense_model_date VARCHAR(32) NULL;
