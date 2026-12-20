#!/usr/bin/env bash
# Recria um banco limpo, aplica stubs + migrations e roda os testes.
# Uso: PGHOST=/tmp PGPORT=5433 PGUSER=postgres tests/run.sh
set -euo pipefail
cd "$(dirname "$0")/.."
DB=${DB:-financas_test}
export PGHOST=${PGHOST:-/tmp} PGPORT=${PGPORT:-5433} PGUSER=${PGUSER:-postgres}
dropdb --if-exists "$DB" >/dev/null; createdb "$DB"
P="psql -X -q -v ON_ERROR_STOP=1 -d $DB"
$P -f tests/00_supabase_stubs.sql
for f in supabase/migrations/*.sql; do
  case "$f" in *.down.sql) continue;; esac
  echo "▶ migration $(basename "$f")"; $P -f "$f"
done
for t in tests/[1-9]*.sql; do
  echo; echo "════════ $(basename "$t") ════════"
  $P -f "$t"
done
echo; echo "✅ TODOS OS TESTES PASSARAM"
