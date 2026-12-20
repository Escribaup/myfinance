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
# schema legado simulado (formato real de julio-hub.investimentos.carteira) p/ testar a ponte
$P -c "CREATE SCHEMA investimentos; CREATE TABLE investimentos.carteira (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), classe_ativo text, descricao text, quantidade numeric, valor_atual numeric, data_snapshot date, criado_em timestamptz DEFAULT now());
INSERT INTO investimentos.carteira (classe_ativo, descricao, valor_atual, data_snapshot) VALUES
 ('caixa','Ponto de partida tratado como caixa',360000,'2026-09-09'),
 ('renda_fixa','POSIÇÃO PARCIAL: Itaú, Cofrinho, 100% do CDI',101159.28,'2026-11-30'),
 ('renda_fixa','POSIÇÃO PARCIAL Nubank: CDB Paraná Banco 106% CDI',10054.60,'2026-11-30'),
 ('renda_fixa','POSIÇÃO PARCIAL Nubank: LCA Banco BV prefixada',501.48,'2026-11-30');
GRANT USAGE ON SCHEMA investimentos TO authenticated;"
for f in supabase/migrations/*.sql; do
  case "$f" in *.down.sql) continue;; esac
  case "$f" in *.down.sql) continue;; esac
  echo "▶ migration $(basename "$f")"; $P -f "$f"
done
for t in tests/[1-9]*.sql; do
  echo; echo "════════ $(basename "$t") ════════"
  $P -f "$t"
done
echo; echo "✅ TODOS OS TESTES PASSARAM"
