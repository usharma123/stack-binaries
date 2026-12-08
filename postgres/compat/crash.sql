-- Run against a running server on the seeded cluster, then kill -9 the postmaster: work
-- committed after the last checkpoint, which the next start (possibly another build) must
-- recover from WAL. verify.sql then expects 450 rows.
\set ON_ERROR_STOP 1
\c app
CHECKPOINT;
INSERT INTO people (name_icu, name_libc, name_default, email, pw, created, born, doc, blob)
SELECT 'Crash ' || g, 'Crash ' || g, 'Crash ' || g, 'crash' || g || '@x.io', 'x',
       timestamptz '2026-06-01 00:00:00+00' + g * interval '1 minute', '2000-01-01',
       jsonb_build_object('crash', g), repeat('z', 3000)
FROM generate_series(1, 50) g;
UPDATE people SET doc = doc || '{"touched": true}' WHERE (doc->>'g')::int % 10 = 0;
CREATE INDEX people_crash ON people (name_icu, created);
