-- =============================================================================
-- Finanças Julio — 0025 · % do CDI sem distorção (ISSUE-05)
--
-- Só troca financas._desempenho_ativo (cálculo de leitura; não muda dados):
-- 1. O período termina no máximo no dia seguinte à última taxa do CDI publicada.
--    Antes, a posição trazia um dia de rendimento a mais que o CDI.
-- 2. "No mês" só aparece quando há valor conhecido no começo do mês.
--    Antes, o rendimento acumulado desde a compra entrava todo no mês.
--
-- DOWN: recriar a versão da 0024:
--   CREATE OR REPLACE FUNCTION financas._desempenho_ativo(p_ativo uuid, p_inicio date, p_fim date)
--   RETURNS TABLE (inicio date, fim date, ganho numeric, ganho_cdi numeric, capital_dias numeric)
--   LANGUAGE plpgsql STABLE SET search_path = '' AS $$
--   DECLARE v0 numeric; v1 numeric; vf numeric; vc numeric; vd numeric; v_cdi_ate date;
--   BEGIN
--     SELECT greatest(p_inicio, coalesce(a.comparar_desde, a.data_inicio)) INTO inicio
--       FROM financas.ativos a WHERE a.id = p_ativo AND a.acompanha_cdi;
--     SELECT max(x.data) INTO fim FROM financas.posicoes x WHERE x.ativo_id = p_ativo AND x.data <= p_fim;
--     IF fim IS NULL THEN
--       SELECT max(m.data) INTO fim FROM financas._movimentos_ativo(p_ativo) m WHERE m.rendimento <> 0 AND m.data <= p_fim;
--     END IF;
--     IF inicio IS NULL OR fim IS NULL OR fim <= inicio THEN RETURN; END IF;
--   
--     v0 := financas._valor_ativo(p_ativo, inicio);
--     v1 := financas._valor_ativo(p_ativo, fim);
--     SELECT coalesce(sum(m.fluxo), 0), coalesce(sum(m.fluxo * (financas.cdi_fator(m.data, fim) - 1)), 0),
--            coalesce(sum(m.fluxo * (fim - m.data)), 0)
--       INTO vf, vc, vd
--       FROM financas._movimentos_ativo(p_ativo) m WHERE m.data > inicio AND m.data <= fim AND m.fluxo <> 0;
--     ganho := v1 - v0 - vf;
--     capital_dias := v0 * (fim - inicio) + vd;
--     -- Série do CDI atrasada mais de 5 dias: não compara (evita % inflado)
--     SELECT max(c.data) INTO v_cdi_ate FROM financas.cdi_diario c;
--     IF v_cdi_ate >= fim - 5 AND EXISTS (SELECT 1 FROM financas.cdi_diario c WHERE c.data <= inicio + 5) THEN
--       ganho_cdi := v0 * (financas.cdi_fator(inicio, fim) - 1) + vc;
--     END IF;
--     RETURN NEXT;
--   END $$;
-- =============================================================================

CREATE OR REPLACE FUNCTION financas._desempenho_ativo(p_ativo uuid, p_inicio date, p_fim date)
RETURNS TABLE (inicio date, fim date, ganho numeric, ganho_cdi numeric, capital_dias numeric)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE v0 numeric; v1 numeric; vf numeric; vc numeric; vd numeric; v_cdi_ate date; v_base date;
BEGIN
  -- A posição do dia X já traz o rendimento até X-1: só vale até o dia seguinte à última taxa do CDI
  SELECT max(c.data) INTO v_cdi_ate FROM financas.cdi_diario c;
  p_fim := least(p_fim, v_cdi_ate + 1);
  SELECT greatest(p_inicio, coalesce(a.comparar_desde, a.data_inicio)), coalesce(a.comparar_desde, a.data_inicio) INTO inicio, v_base
    FROM financas.ativos a WHERE a.id = p_ativo AND a.acompanha_cdi;
  SELECT max(x.data) INTO fim FROM financas.posicoes x WHERE x.ativo_id = p_ativo AND x.data <= p_fim;
  IF fim IS NULL THEN
    SELECT max(m.data) INTO fim FROM financas._movimentos_ativo(p_ativo) m WHERE m.rendimento <> 0 AND m.data <= p_fim;
  END IF;
  IF inicio IS NULL OR fim IS NULL OR fim <= inicio THEN RETURN; END IF;
  -- Começo no meio da vida do ativo exige valor conhecido até 7 dias antes; senão o ganho antigo entraria no período
  IF inicio > v_base
     AND NOT EXISTS (SELECT 1 FROM financas.posicoes x WHERE x.ativo_id = p_ativo AND x.data BETWEEN inicio - 7 AND inicio)
     AND NOT EXISTS (SELECT 1 FROM financas._movimentos_ativo(p_ativo) m WHERE m.rendimento <> 0 AND m.data BETWEEN inicio - 7 AND inicio) THEN
    RETURN;
  END IF;

  v0 := financas._valor_ativo(p_ativo, inicio);
  v1 := financas._valor_ativo(p_ativo, fim);
  SELECT coalesce(sum(m.fluxo), 0), coalesce(sum(m.fluxo * (financas.cdi_fator(m.data, fim) - 1)), 0),
         coalesce(sum(m.fluxo * (fim - m.data)), 0)
    INTO vf, vc, vd
    FROM financas._movimentos_ativo(p_ativo) m WHERE m.data > inicio AND m.data <= fim AND m.fluxo <> 0;
  ganho := v1 - v0 - vf;
  capital_dias := v0 * (fim - inicio) + vd;
  IF EXISTS (SELECT 1 FROM financas.cdi_diario c WHERE c.data <= inicio + 5) THEN
    ganho_cdi := v0 * (financas.cdi_fator(inicio, fim) - 1) + vc;
  END IF;
  RETURN NEXT;
END $$;
