#!/bin/sh
# Executed or sourced by postgres:16-alpine entrypoint; subshell isolates `set -eu`.
(
  set -eu

  : "${POSTGRES_USER:?POSTGRES_USER is required}"
  : "${POSTGRES_DB:?POSTGRES_DB is required}"
  : "${APP_DB_USER:?APP_DB_USER is required}"
  : "${APP_DB_PASSWORD:?APP_DB_PASSWORD is required}"

  psql \
    -v ON_ERROR_STOP=1 \
    --username "$POSTGRES_USER" \
    --dbname "$POSTGRES_DB" \
    -v postgres_db="$POSTGRES_DB" \
    -v app_db_user="$APP_DB_USER" \
    -v app_db_password="$APP_DB_PASSWORD" \
    -f /opt/db/init.sql
)
