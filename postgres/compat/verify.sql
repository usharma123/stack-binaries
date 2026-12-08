-- Read back what seed.sql (and, in the crash scenario, crash.sql) wrote, asserting as it
-- goes: any check that does not hold raises an error, and psql (ON_ERROR_STOP) exits
-- non-zero. Requires the psql variable `scenario` (clean or crash; open-cluster.sh passes
-- it); without it the first statement fails. Lines starting with `fact` are results that
-- must be identical between builds: open-cluster.sh compares them with an expected file.
\set ON_ERROR_STOP 1
\c app
SELECT set_config('verify.scenario', :'scenario', false) \g /dev/null

-- Rows, exactly as the scenario left them; ids unique.
DO $$ DECLARE sc text := current_setting('verify.scenario'); n int; d int; seeded int; crash int; touched int; BEGIN
  IF sc NOT IN ('clean', 'crash') THEN RAISE EXCEPTION 'scenario must be clean or crash, not %', sc; END IF;
  SELECT count(*), count(DISTINCT id), count(*) FILTER (WHERE doc ? 'g'), count(*) FILTER (WHERE doc ? 'crash'),
         count(*) FILTER (WHERE doc ? 'touched')
    INTO n, d, seeded, crash, touched FROM people;
  IF n <> d THEN RAISE EXCEPTION 'people has % rows but % distinct ids', n, d; END IF;
  IF seeded <> 400 OR (SELECT count(DISTINCT (doc->>'g')::int) FROM people WHERE doc ? 'g') <> 400
     OR EXISTS (SELECT FROM people WHERE doc ? 'g' AND (doc->>'g')::int NOT BETWEEN 1 AND 400) THEN
    RAISE EXCEPTION 'the 400 seeded rows are not all present (% rows with g)', seeded; END IF;
  IF sc = 'clean' THEN
    IF n <> 400 OR crash <> 0 OR touched <> 0 THEN
      RAISE EXCEPTION 'clean: want 400 rows, no crash rows, no updated rows; have %, %, %', n, crash, touched; END IF;
  ELSE
    IF n <> 450 THEN RAISE EXCEPTION 'crash: want 450 rows, have %', n; END IF;
    -- the 50 rows crash.sql inserted, each as written
    IF (SELECT count(DISTINCT (doc->>'crash')::int) FROM people
         WHERE doc ? 'crash' AND (doc->>'crash')::int BETWEEN 1 AND 50
           AND name_icu = 'Crash ' || (doc->>'crash') AND email = 'crash' || (doc->>'crash') || '@x.io'
           AND created = timestamptz '2026-06-01 00:00:00+00' + (doc->>'crash')::int * interval '1 minute') <> 50
       OR crash <> 50 THEN
      RAISE EXCEPTION 'crash: the 50 inserted rows are not all present as written (% crash rows)', crash; END IF;
    -- the 40 rows crash.sql updated (g divisible by 10) carry the new value, and no others do
    IF (SELECT count(*) FROM people WHERE doc ? 'g' AND (doc->>'g')::int % 10 = 0 AND doc->'touched' = 'true'::jsonb) <> 40
       OR touched <> 40 THEN
      RAISE EXCEPTION 'crash: want the 40 updated rows with touched=true, have % rows touched', touched; END IF;
  END IF;
END $$;

-- Every fixture value, in both scenarios: each seeded row (g = 1..400) against seed.sql's
-- formula, its password against its plaintext 'pw<g>', and (crash) each inserted row
-- (c = 1..50) against crash.sql's literals. The array is seed.sql's, character for character.
DO $$ DECLARE sc text := current_setting('verify.scenario'); bad int; which text; BEGIN
  SELECT count(*), string_agg(g::text, ',' ORDER BY g) INTO bad, which FROM (
    SELECT (doc->>'g')::int AS g, p.*, e.n FROM people p,
      LATERAL (SELECT (ARRAY['Émile','émile','Zoë','zoe','Ångström','angstrom','Ole','Øle','résumé','resume','Straße','strasse','ﬁle','file','Ćwierć','cwierc'])[1 + (doc->>'g')::int % 16] || ' ' || (doc->>'g') AS n) e
     WHERE doc ? 'g') r
   WHERE name_icu::text COLLATE "C" IS DISTINCT FROM n
      OR name_libc::text COLLATE "C" IS DISTINCT FROM n
      OR name_default COLLATE "C" IS DISTINCT FROM n
      OR email::text COLLATE "C" IS DISTINCT FROM 'User' || g || '@Example.COM'
      OR pw IS DISTINCT FROM crypt('pw' || g, pw)
      OR created IS DISTINCT FROM timestamptz '2026-01-01 00:00:00+00' + g * interval '37 minutes'
      OR born IS DISTINCT FROM timestamp '1990-01-01' + g * interval '1 day'
      OR (doc - 'touched') IS DISTINCT FROM jsonb_build_object('g', g, 'tags', jsonb_build_array('t' || (g % 7), 'x'),
                                                                'nested', jsonb_build_object('even', g % 2 = 0))
      OR (doc ? 'touched' AND (sc <> 'crash' OR g % 10 <> 0 OR doc->'touched' IS DISTINCT FROM 'true'::jsonb))
      OR attrs IS DISTINCT FROM hstore('k', g::text)
      OR path IS DISTINCT FROM ('top.mid' || (g % 5) || '.leaf' || g)::ltree
      OR md5(blob) IS DISTINCT FROM md5(repeat(md5(g::text), 200))
      OR rid IS NULL;
  IF bad > 0 THEN RAISE EXCEPTION '% seeded rows differ from seed.sql (g = %)', bad, left(which, 200); END IF;
  SELECT count(*), string_agg(c::text, ',' ORDER BY c) INTO bad, which FROM (
    SELECT (doc->>'crash')::int AS c, p.* FROM people p WHERE doc ? 'crash') r
   WHERE name_icu::text COLLATE "C" IS DISTINCT FROM 'Crash ' || c
      OR name_libc::text COLLATE "C" IS DISTINCT FROM 'Crash ' || c
      OR name_default COLLATE "C" IS DISTINCT FROM 'Crash ' || c
      OR email::text COLLATE "C" IS DISTINCT FROM 'crash' || c || '@x.io'
      OR pw IS DISTINCT FROM 'x'
      OR created IS DISTINCT FROM timestamptz '2026-06-01 00:00:00+00' + c * interval '1 minute'
      OR born IS DISTINCT FROM timestamp '2000-01-01'
      OR doc IS DISTINCT FROM jsonb_build_object('crash', c)
      OR attrs IS NOT NULL OR path IS NOT NULL
      OR md5(blob) IS DISTINCT FROM md5(repeat('z', 3000))
      OR rid IS NULL;
  IF bad > 0 THEN RAISE EXCEPTION '% crash-inserted rows differ from crash.sql (c = %)', bad, left(which, 200); END IF;
  IF EXISTS (SELECT FROM people WHERE NOT (doc ? 'g') AND NOT (doc ? 'crash')) THEN
    RAISE EXCEPTION 'rows that are neither seeded nor crash-inserted'; END IF;
END $$;

-- Every collation and database: the version recorded at creation equals the version the
-- running server's libraries report (null-safe: both null is equal).
DO $$ DECLARE n int; which text; BEGIN
  SELECT count(*), string_agg(format('%s %s<>%s', collname, collversion, pg_collation_actual_version(oid)), ', ')
    INTO n, which FROM pg_collation
   WHERE collversion IS DISTINCT FROM pg_collation_actual_version(oid);
  IF n > 0 THEN RAISE EXCEPTION 'collation versions differ: %', which; END IF;
  SELECT count(*), string_agg(format('%s %s<>%s', datname, datcollversion, pg_database_collation_actual_version(oid)), ', ')
    INTO n, which FROM pg_database
   WHERE datcollversion IS DISTINCT FROM pg_database_collation_actual_version(oid);
  IF n > 0 THEN RAISE EXCEPTION 'database collation versions differ: %', which; END IF;
END $$;

-- Every lz4-compressed value decodes to what the seed formula wrote.
DO $$ DECLARE bad int; not_lz4 int; BEGIN
  SELECT count(*) FILTER (WHERE md5(blob) IS DISTINCT FROM md5(CASE
           WHEN doc ? 'g' THEN repeat(md5(doc->>'g'), 200)
           WHEN doc ? 'crash' THEN repeat('z', 3000) END)),
         count(*) FILTER (WHERE pg_column_compression(blob) IS DISTINCT FROM 'lz4')
    INTO bad, not_lz4 FROM people;
  IF bad > 0 THEN RAISE EXCEPTION '% lz4 values decode wrongly', bad; END IF;
  IF not_lz4 > 0 THEN RAISE EXCEPTION '% values are not lz4-compressed', not_lz4; END IF;
END $$;

-- Extensions: installed, and their modules load and work.
DO $$ DECLARE missing text; BEGIN
  SELECT string_agg(e, ', ') INTO missing FROM unnest(ARRAY['uuid-ossp','pgcrypto','citext','hstore','pg_trgm',
         'pg_stat_statements','amcheck','btree_gist','ltree']) e WHERE e NOT IN (SELECT extname FROM pg_extension);
  IF missing IS NOT NULL THEN RAISE EXCEPTION 'extensions missing: %', missing; END IF;
  IF uuid_generate_v4() IS NULL OR gen_random_uuid() IS NULL THEN RAISE EXCEPTION 'uuid functions failed'; END IF;
  IF encode(digest('abc', 'sha256'), 'hex') <> 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' THEN
    RAISE EXCEPTION 'pgcrypto digest is wrong'; END IF;
  -- a missing row must fail too, not give NULL and skip the check
  IF (SELECT count(*) FROM people WHERE email = 'user17@example.com') <> 1 THEN
    RAISE EXCEPTION 'the user17 row is missing'; END IF;
  IF NOT coalesce((SELECT pw = crypt('pw17', pw) FROM people WHERE email = 'user17@example.com'), false) THEN
    RAISE EXCEPTION 'pgcrypto crypt() does not verify a stored hash'; END IF;
  IF NOT ('ABC'::citext = 'abc'::citext) OR similarity('angstrom', 'angström') <= 0
     OR (hstore('k', 'v') -> 'k') <> 'v' OR NOT ('top.mid2.leaf7'::ltree <@ 'top.mid2') THEN
    RAISE EXCEPTION 'an extension function gives a wrong result'; END IF;
END $$;
LOAD 'pg_stat_statements';

-- Index results equal a sequential-scan baseline, and each indexed run really used the index.
CREATE FUNCTION pg_temp.run_hash(q text, use_index boolean, idx text, ordered boolean) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE r record; plan text := ''; h text;
BEGIN
  PERFORM set_config('enable_seqscan', CASE WHEN use_index THEN 'off' ELSE 'on' END, true);
  PERFORM set_config('enable_indexscan', CASE WHEN use_index THEN 'on' ELSE 'off' END, true);
  -- An ordered check tests the B-tree's order, so it must be read by an ordered index scan,
  -- not a bitmap scan of some other index followed by a sort.
  PERFORM set_config('enable_bitmapscan', CASE WHEN use_index AND NOT ordered THEN 'on' ELSE 'off' END, true);
  PERFORM set_config('enable_indexonlyscan', CASE WHEN use_index THEN 'on' ELSE 'off' END, true);
  FOR r IN EXECUTE 'EXPLAIN (COSTS OFF) ' || q LOOP plan := plan || r."QUERY PLAN" || E'\n'; END LOOP;
  IF use_index AND ordered AND plan !~ ('Index (Only )?Scan using ' || idx) THEN
    RAISE EXCEPTION 'ordered check did not read % by an index scan for %: %', idx, q, plan; END IF;
  IF use_index AND plan !~ idx THEN RAISE EXCEPTION 'index % not used for %: %', idx, q, plan; END IF;
  IF NOT use_index AND plan ~ '(Index|Bitmap)' THEN RAISE EXCEPTION 'baseline used an index for %: %', q, plan; END IF;
  IF ordered THEN
    EXECUTE 'SELECT md5(coalesce(string_agg(x::text, E''\n''), '''')) FROM (' || q || ') s(x)' INTO h;
  ELSE
    EXECUTE 'SELECT md5(coalesce(string_agg(x::text, E''\n'' ORDER BY x::text), '''')) FROM (' || q || ') s(x)' INTO h;
  END IF;
  RETURN h;
END $$;
CREATE FUNCTION pg_temp.check_index(label text, q text, idx text, ordered boolean) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE seq text := pg_temp.run_hash(q, false, idx, ordered); ind text := pg_temp.run_hash(q, true, idx, ordered);
BEGIN
  IF seq IS DISTINCT FROM ind THEN
    RAISE EXCEPTION '%: index % gives %, sequential scan gives %', label, idx, ind, seq;
  END IF;
  RETURN ind;
END $$;
SELECT 'fact', 'gin_jsonb', pg_temp.check_index('gin_jsonb',
  $q$SELECT id FROM people WHERE doc @> '{"tags":["t3"]}'$q$, 'people_doc', false);
SELECT 'fact', 'gin_trgm', pg_temp.check_index('gin_trgm',
  $q$SELECT id FROM people WHERE name_default LIKE '%ngstr%'$q$, 'people_trgm', false);
SELECT 'fact', 'gist_btree', pg_temp.check_index('gist_btree',
  $q$SELECT id FROM people WHERE born BETWEEN '1990-03-01' AND '1990-06-01'$q$, 'people_gist', false);
SELECT 'fact', 'gist_ltree', pg_temp.check_index('gist_ltree',
  $q$SELECT id FROM people WHERE path <@ 'top.mid2'$q$, 'people_path', false);
SELECT 'fact', 'hash', pg_temp.check_index('hash',
  $q$SELECT id FROM people WHERE rid = (SELECT rid FROM people WHERE email = 'user17@example.com')$q$, 'people_hash', false);
SELECT 'fact', 'btree_icu_order', pg_temp.check_index('btree_icu_order',
  $q$SELECT name_icu FROM people WHERE name_icu >= 'r' ORDER BY name_icu$q$, 'people_(icu|crash)', true);
SELECT 'fact', 'btree_libc_order', pg_temp.check_index('btree_libc_order',
  $q$SELECT name_libc FROM people WHERE name_libc >= 'r' ORDER BY name_libc$q$, 'people_libc', true);
SELECT 'fact', 'btree_default_order', pg_temp.check_index('btree_default_order',
  $q$SELECT name_default FROM people WHERE name_default >= 'r' ORDER BY name_default$q$, 'people_default', true);
SELECT 'fact', 'btree_created', pg_temp.check_index('btree_created',
  $q$SELECT id FROM people WHERE created BETWEEN '2026-01-01 05:00+00' AND '2026-01-02 00:00+00'$q$, 'people_created', false);
SELECT 'fact', 'btree_citext', pg_temp.check_index('btree_citext',
  $q$SELECT id FROM people WHERE email = 'USER17@example.com'$q$, 'people_email_key', false);

-- amcheck: B-tree structure and heap consistency (each call raises on corruption), and no
-- heap problems reported.
SELECT count(*) AS btree_indexes_checked FROM (
  SELECT bt_index_parent_check(c.oid, heapallindexed => true, rootdescend => true)
    FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am a ON a.oid = c.relam
   WHERE a.amname = 'btree' AND c.relnamespace IN ('public'::regnamespace, 'pg_catalog'::regnamespace)) t \gset
DO $$ BEGIN
  IF (SELECT count(*) FROM verify_heapam('people')) <> 0 THEN
    RAISE EXCEPTION 'verify_heapam reports % problems', (SELECT count(*) FROM verify_heapam('people')); END IF;
END $$;

-- Facts that must match between builds.
SELECT 'fact', 'rows', count(*), sum(length(blob)) FROM people;
SELECT 'fact', 'extensions', string_agg(extname || ' ' || extversion, ', ' ORDER BY extname) FROM pg_extension;
SELECT 'fact', 'icu_collator', collversion FROM pg_collation WHERE collname = 'en-x-icu';
SELECT 'fact', 'icu_order', md5(string_agg(name_icu, '|' ORDER BY name_icu)) FROM people;
SELECT 'fact', 'libc_order', md5(string_agg(name_libc, '|' ORDER BY name_libc)) FROM people;
SELECT 'fact', 'default_order', md5(string_agg(name_default, '|' ORDER BY name_default)) FROM people;
SELECT 'fact', 'btree_indexes_checked', :'btree_indexes_checked';
