-- Run with psql on a stopped replication route. Preview unless -v apply=on.
\set ON_ERROR_STOP on
\if :{?apply}
\else
    \set apply off
\endif

SELECT pubname, pubviaroot, pubgencols
FROM pg_catalog.pg_publication
WHERE pubname = 'p_ddl' AND (pubviaroot OR pubgencols <> 'n');

SELECT p.pubname, n.nspname
FROM pg_catalog.pg_publication_namespace m
JOIN pg_catalog.pg_publication p ON p.oid = m.pnpubid
JOIN pg_catalog.pg_namespace n ON n.oid = m.pnnspid
WHERE n.nspname = 'ddlsync'
ORDER BY p.pubname;

\if :apply
BEGIN;
SET LOCAL search_path = pg_catalog;
-- Reserved publication DDL is normally rejected. Limit native DDL to this
-- maintenance transaction, including cases with several schema conflicts.
SET LOCAL pg_ddlsync.enabled = off;
DO $$
DECLARE
    pub name;
    extra regclass;
BEGIN
    IF NOT EXISTS (SELECT FROM pg_extension WHERE extname = 'pg_ddlsync') THEN
        RAISE EXCEPTION 'pg_ddlsync is not installed in this database';
    END IF;

    -- Only the two legacy options may differ from the channel definition.
    IF NOT EXISTS (
        SELECT FROM pg_publication p
        JOIN pg_publication_rel r ON r.prpubid = p.oid
        WHERE p.pubname = 'p_ddl' AND p.pubinsert
          AND NOT (p.pubupdate OR p.pubdelete OR p.pubtruncate
                   OR p.puballtables OR p.puballsequences)
          AND r.prrelid = 'ddlsync.ddl_channel'::regclass
          AND NOT r.prexcept AND r.prqual IS NULL AND r.prattrs IS NULL
          AND NOT EXISTS (SELECT FROM pg_publication_rel
                          WHERE prpubid = p.oid AND oid <> r.oid)
          AND NOT EXISTS (SELECT FROM pg_publication_namespace WHERE pnpubid = p.oid)
    ) THEN
        RAISE EXCEPTION 'unexpected p_ddl definition, inspect the channel before upgrading';
    END IF;

    IF EXISTS (SELECT FROM pg_publication WHERE pubname = 'p_ddl'
               AND (pubviaroot OR pubgencols <> 'n')) THEN
        ALTER PUBLICATION p_ddl SET (publish_via_partition_root = false,
                                     publish_generated_columns = 'none');
    END IF;

    FOR pub IN
        SELECT p.pubname FROM pg_publication_namespace m
        JOIN pg_publication p ON p.oid = m.pnpubid
        WHERE m.pnnspid = 'ddlsync'::regnamespace
        ORDER BY p.oid
    LOOP
        SELECT oid INTO extra FROM pg_class
        WHERE relnamespace = 'ddlsync'::regnamespace AND relkind IN ('r', 'p')
          AND relname NOT IN ('ddl_channel', 'managed_tables')
        LIMIT 1;
        IF FOUND THEN
            RAISE EXCEPTION 'review table % before removing schema ddlsync from publication %', extra, pub;
        END IF;
        EXECUTE format('ALTER PUBLICATION %I DROP TABLES IN SCHEMA ddlsync', pub);
    END LOOP;
END;
$$;
COMMIT;
\endif
