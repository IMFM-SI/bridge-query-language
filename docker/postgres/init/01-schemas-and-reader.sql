-- TEMPORARY development setup, run once by the postgres image when the data volume is empty.
-- Creates the dataset schemas (owned by `mathql`, which imports) and the read-only role
-- `mathql_reader` that `mathql --backend postgres` connects as (RUN-01).
-- The password is a throwaway for a local, loopback-only server.

CREATE SCHEMA graphs_small AUTHORIZATION mathql;
CREATE SCHEMA sym_ob_small AUTHORIZATION mathql;

CREATE ROLE mathql_reader LOGIN PASSWORD 'mathql_reader';
ALTER ROLE mathql_reader SET default_transaction_read_only = on;

-- Nothing in `public` for anyone but the owner; PostgreSQL 15+ already denies CREATE there.
REVOKE ALL ON SCHEMA public FROM PUBLIC;

GRANT USAGE ON SCHEMA graphs_small, sym_ob_small TO mathql_reader;
-- Tables `mathql` creates later in these schemas are readable, and only readable.
ALTER DEFAULT PRIVILEGES FOR ROLE mathql IN SCHEMA graphs_small, sym_ob_small
  GRANT SELECT ON TABLES TO mathql_reader;
