\set ON_ERROR_STOP 1
CREATE DATABASE app;
\c app
CREATE EXTENSION "uuid-ossp"; CREATE EXTENSION pgcrypto; CREATE EXTENSION citext;
CREATE EXTENSION hstore; CREATE EXTENSION pg_trgm; CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION amcheck; CREATE EXTENSION btree_gist; CREATE EXTENSION ltree;
CREATE TABLE people (
  id uuid PRIMARY KEY DEFAULT uuid_generate_v4(),
  rid uuid NOT NULL DEFAULT gen_random_uuid(),
  name_icu text COLLATE "en-x-icu" NOT NULL,
  name_libc text COLLATE "en_US.UTF-8" NOT NULL,
  name_default text NOT NULL,
  email citext UNIQUE NOT NULL,
  pw text NOT NULL,
  created timestamptz NOT NULL,
  born timestamp NOT NULL,
  doc jsonb NOT NULL,
  attrs hstore,
  path ltree,
  blob text COMPRESSION lz4
);
INSERT INTO people (name_icu, name_libc, name_default, email, pw, created, born, doc, attrs, path, blob)
SELECT n, n, n, 'User'||g||'@Example.COM', crypt('pw'||g, gen_salt('bf', 4)),
       timestamptz '2026-01-01 00:00:00+00' + g * interval '37 minutes',
       timestamp '1990-01-01' + g * interval '1 day',
       jsonb_build_object('g', g, 'tags', jsonb_build_array('t'||(g%7), 'x'), 'nested', jsonb_build_object('even', g%2=0)),
       hstore('k', g::text), ('top.mid'||(g%5)||'.leaf'||g)::ltree,
       repeat(md5(g::text), 200)
FROM generate_series(1, 400) g,
     LATERAL (SELECT (ARRAY['Émile','émile','Zoë','zoe','Ångström','angstrom','Ole','Øle','résumé','resume','Straße','strasse','ﬁle','file','Ćwierć','cwierc'])[1 + g % 16] || ' ' || g AS n) s;
CREATE INDEX people_icu ON people (name_icu);
CREATE INDEX people_libc ON people (name_libc);
CREATE INDEX people_default ON people (name_default);
CREATE INDEX people_created ON people (created);
CREATE INDEX people_doc ON people USING gin (doc jsonb_path_ops);
CREATE INDEX people_trgm ON people USING gin (name_default gin_trgm_ops);
CREATE INDEX people_gist ON people USING gist (born, name_default);
CREATE INDEX people_path ON people USING gist (path);
CREATE INDEX people_hash ON people USING hash (rid);
ANALYZE people;
CHECKPOINT;
