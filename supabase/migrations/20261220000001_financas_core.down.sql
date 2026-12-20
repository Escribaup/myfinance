-- DOWN (reverte TODAS as migrations 0001–0007 do schema financas).
-- ⚠️ Destrutivo: apaga todos os dados do app. Exportar antes (pg_dump -n financas).
-- Não toca no schema legado `investimentos`.
DROP SCHEMA IF EXISTS financas CASCADE;
