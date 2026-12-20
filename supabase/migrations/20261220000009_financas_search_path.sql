-- 0009 — fixa search_path das funções auxiliares (advisor 0011_function_search_path_mutable).
-- DOWN: ALTER FUNCTION ... RESET search_path; para cada uma (ou DROP SCHEMA financas CASCADE).
ALTER FUNCTION financas.aliquota_ir(integer) SET search_path = financas, pg_temp;
ALTER FUNCTION financas.dia_no_mes(date, integer) SET search_path = financas, pg_temp;
ALTER FUNCTION financas.hash_transacao(uuid, date, numeric, text, integer) SET search_path = financas, pg_temp;
ALTER FUNCTION financas.normalizar(text) SET search_path = financas, pg_temp;
ALTER FUNCTION financas.regra_casa(financas.regras, text, numeric, uuid) SET search_path = financas, pg_temp;
