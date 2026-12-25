-- =============================================================================
-- 0021 — Fluxo de caixa em uma chamada só
--  A tela pedia os 14 meses em 8 consultas simultâneas, e cada uma refazia a projeção inteira.
--  Juntas passavam do limite de 8 s ("statement timeout").
--  1) fluxo_caixa_tela devolve tabela, saldos e projeção juntos, em jsonb (sem o corte de 1.000 linhas).
--  2) As consultas do fluxo ganham 25 s de prazo; as demais seguem com 8 s.
-- Nenhum valor muda: a função nova só junta o resultado das que já existem.
--
-- DOWN (nesta ordem):
--   DROP FUNCTION financas.fluxo_caixa_tela(uuid, date, date);
--   ALTER FUNCTION financas.fluxo_caixa_atividades(uuid, date, date) RESET statement_timeout;
--   ALTER FUNCTION financas.fluxo_caixa_resumo(uuid, date, date) RESET statement_timeout;
--   ALTER FUNCTION financas.projecao_caixa(uuid, date, date) RESET statement_timeout;
-- =============================================================================

CREATE FUNCTION financas.fluxo_caixa_tela(p_familia uuid, p_inicio date, p_fim date)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = '' SET statement_timeout = '25s' AS $$
  SELECT jsonb_build_object(
    'linhas',   coalesce((SELECT jsonb_agg(to_jsonb(a) ORDER BY a.mes, a.natureza, a.ordem)
                            FROM financas.fluxo_caixa_atividades(p_familia, p_inicio, p_fim) a), '[]'),
    'resumo',   coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.mes)
                            FROM financas.fluxo_caixa_resumo(p_familia, p_inicio, p_fim) r), '[]'),
    'projecao', coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.mes, p.categoria_id)
                            FROM financas.projecao_caixa(p_familia, p_inicio, p_fim) p), '[]'));
$$;
REVOKE EXECUTE ON FUNCTION financas.fluxo_caixa_tela(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION financas.fluxo_caixa_tela(uuid, date, date) TO authenticated, service_role;

-- a API lê este prazo na definição da função e o aplica antes de executar
ALTER FUNCTION financas.fluxo_caixa_atividades(uuid, date, date) SET statement_timeout = '25s';
ALTER FUNCTION financas.fluxo_caixa_resumo(uuid, date, date) SET statement_timeout = '25s';
ALTER FUNCTION financas.projecao_caixa(uuid, date, date) SET statement_timeout = '25s';
