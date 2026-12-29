-- Executed by db/init.sh on PostgreSQL 16 first startup.
-- Required psql variables: postgres_db, app_db_user, app_db_password

SELECT format(
    'CREATE ROLE %I WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS',
    :'app_db_user',
    :'app_db_password'
)
WHERE NOT EXISTS (
    SELECT 1 FROM pg_roles WHERE rolname = :'app_db_user'
)
\gexec

SELECT format(
    'ALTER ROLE %I WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS',
    :'app_db_user',
    :'app_db_password'
)
\gexec

CREATE TABLE IF NOT EXISTS public.items (
    id SERIAL PRIMARY KEY,
    name TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Enforce least-privilege access for the application account.
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON TABLE public.items FROM PUBLIC;

GRANT CONNECT ON DATABASE :"postgres_db" TO :"app_db_user";
GRANT USAGE ON SCHEMA public TO :"app_db_user";
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.items TO :"app_db_user";
GRANT USAGE, SELECT ON SEQUENCE public.items_id_seq TO :"app_db_user";
