-- =============================================================================
-- 0022 — Grupo Financiamentos do fluxo de caixa: só o que já está contratado
--  • Cartão — parcelas: somente as parcelas de compras já feitas; deixa de supor novas compras a prazo.
--  • Financiamentos: repete a última parcela paga (amortização, juros e seguros) enquanto houver saldo
--    devedor. Juros avulsos de conta (cheque especial) deixam de entrar na previsão.
--  • Empréstimos, rotativo e demais itens do grupo: nenhuma previsão.
-- Operacional e investimentos não mudam. Nenhum lançamento é alterado.
--
-- DOWN: recriar financas.projecao_caixa com o corpo da migration 0017 e SET statement_timeout = '25s' (0021).
-- =============================================================================

CREATE OR REPLACE FUNCTION financas.projecao_caixa(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (mes date, categoria_id uuid, historico numeric, comprometido numeric, ajuste numeric,
               previsto numeric, complemento numeric)
LANGUAGE sql STABLE SET search_path = '' SET statement_timeout = '25s' AS $$
  WITH h AS (
    SELECT date_trunc('month', financas.hoje())::date AS atual, extract(day FROM financas.hoje()) >= 20 AS fechado
  ), par AS (
    SELECT (CASE WHEN fechado THEN atual + interval '1 month' ELSE atual END)::date AS m0,
           (atual + interval '12 months')::date AS m1,
           (CASE WHEN fechado THEN atual ELSE atual - interval '1 month' END)::date AS b1,
           greatest((atual - interval '12 months')::date, date_trunc('month', coalesce(
             (SELECT c.data_inicio FROM financas.config_familia c WHERE c.familia_id = p_familia),
             (SELECT min(l.data_competencia) FROM financas.lancamentos l WHERE l.familia_id = p_familia)))::date) AS b0
      FROM h
  ), base AS (
    SELECT par.*, (b1 + interval '1 month - 1 day')::date AS b1f,
           (extract(year FROM age(b1, b0)) * 12 + extract(month FROM age(b1, b0)) + 1)::int AS n
      FROM par WHERE b1 >= b0
  ), meses AS (
    SELECT g::date AS mes FROM par, generate_series(greatest(par.m0, date_trunc('month', p_inicio)::date),
                                                    least(par.m1, date_trunc('month', p_fim)::date), interval '1 month') g
  ), fin AS (   -- grupo Financiamentos do fluxo de caixa: não entra em média nenhuma
    SELECT k.id FROM financas.categorias k
     WHERE k.familia_id = p_familia AND k.nivel = 3
       AND coalesce(k.atividade, CASE WHEN k.codigo LIKE 'P.3.%' OR k.codigo IN ('5.10.1.01','5.10.1.04')
                                      THEN 'financiamento' END) = 'financiamento'
  ), contrato AS (   -- última parcela paga de cada financiamento com saldo devedor
    SELECT DISTINCT ON (p.conta_id) p.conta_id, l.id
      FROM base
      JOIN financas.lancamentos l ON l.familia_id = p_familia AND l.data_pagamento <= base.b1f
      JOIN financas.partidas p ON p.lancamento_id = l.id AND p.debito > 0
      JOIN financas.contas c ON c.id = p.conta_id
      JOIN financas.categorias k ON k.id = c.categoria_id AND k.codigo = 'P.3.2.02'
     WHERE l.tipo = 'normal' AND NOT l.estornado
       AND (SELECT sum(s.credito - s.debito) FROM financas.partidas s WHERE s.conta_id = p.conta_id) > 0
     ORDER BY p.conta_id, l.data_pagamento DESC, l.numero DESC
  ), caixa AS (
    SELECT d.categoria_id, k.codigo, d.mes, sum(d.valor) AS v
      FROM base, financas.fluxo_caixa_detalhe(p_familia, base.b0, base.b1f) d
      JOIN financas.categorias k ON k.id = d.categoria_id
     WHERE d.natureza = 'realizado' AND k.papel IS NULL AND k.codigo NOT LIKE '5.%' AND k.id NOT IN (SELECT fin.id FROM fin)
     GROUP BY 1, 2, 3
  ), hist AS (
    SELECT c.categoria_id, sum(c.v) / max(base.n) AS v
      FROM caixa c, base WHERE c.codigo LIKE '4.%' GROUP BY 1 HAVING sum(c.v) > 0
    UNION ALL
    SELECT c.categoria_id, sum(c.v) / max(base.n)
      FROM caixa c, base WHERE c.codigo LIKE 'P.%' GROUP BY 1
    HAVING count(*) = max(base.n) AND max(base.n) >= 2 AND min(c.v) * max(c.v) > 0
       AND min(abs(c.v)) >= 0.9 * max(abs(c.v))
    UNION ALL
    SELECT c.categoria_id, -sum(p.debito - p.credito) / max(base.n)
      FROM base
      JOIN financas.lancamentos l ON l.familia_id = p_familia AND l.data_competencia BETWEEN base.b0 AND base.b1f
      JOIN financas.partidas p ON p.lancamento_id = l.id
      JOIN financas.contas c ON c.id = p.conta_id AND c.subtipo = 'resultado' AND c.classe = 'despesa'
     WHERE l.tipo <> 'abertura' AND NOT l.estornado AND l.estorno_de IS NULL AND c.categoria_id IS NOT NULL
       AND c.categoria_id NOT IN (SELECT fin.id FROM fin)
       AND EXISTS (SELECT 1 FROM financas.partidas q JOIN financas.contas cq ON cq.id = q.conta_id
                    WHERE q.lancamento_id = l.id AND cq.subtipo IN ('disponivel','cartao'))
       AND NOT EXISTS (SELECT 1 FROM financas.parcelas pa WHERE pa.lancamento_id = l.id AND pa.total_parcelas > 1)
     GROUP BY 1 HAVING sum(p.debito - p.credito) > 0
    UNION ALL   -- financiamento contratado: repete a última parcela paga (amortização, juros e seguros)
    SELECT c.categoria_id, -sum(p.debito - p.credito)
      FROM (SELECT DISTINCT contrato.id FROM contrato) x
      JOIN financas.partidas p ON p.lancamento_id = x.id
      JOIN financas.contas c ON c.id = p.conta_id
     WHERE c.categoria_id IN (SELECT fin.id FROM fin)
     GROUP BY 1
  ), comp AS (   -- realizado no mês + faturas em aberto
    SELECT d.mes, d.categoria_id, sum(d.valor) AS v
      FROM par, financas.fluxo_caixa_detalhe(p_familia, greatest(par.m0, date_trunc('month', p_inicio)::date),
             (least(par.m1, date_trunc('month', p_fim)::date) + interval '1 month - 1 day')::date) d
     WHERE d.categoria_id IS NOT NULL GROUP BY 1, 2
  ), grade AS (
    SELECT m.mes, x.categoria_id FROM meses m
     CROSS JOIN (SELECT hist.categoria_id FROM hist UNION SELECT comp.categoria_id FROM comp) x
    UNION
    SELECT o.mes, o.categoria_id FROM financas.orcamentos o JOIN meses m ON m.mes = o.mes WHERE o.familia_id = p_familia
  ), r AS (
    SELECT g.mes, g.categoria_id, round(hist.v, 2) AS hv, round(coalesce(comp.v, 0), 2) AS cv, o.valor AS aj,
           coalesce(o.valor, round(hist.v, 2), 0) AS alvo
      FROM grade g
      LEFT JOIN hist ON hist.categoria_id = g.categoria_id
      LEFT JOIN comp ON comp.categoria_id = g.categoria_id AND comp.mes = g.mes
      LEFT JOIN financas.orcamentos o ON o.familia_id = p_familia AND o.categoria_id = g.categoria_id AND o.mes = g.mes
  ), f AS (
    SELECT r.*, CASE WHEN alvo < 0 THEN least(alvo, cv) WHEN alvo > 0 THEN greatest(alvo, cv) ELSE cv END AS fv FROM r
  )
  SELECT f.mes, f.categoria_id, coalesce(f.hv, 0), f.cv, f.aj, f.fv, f.fv - f.cv
    FROM f WHERE f.fv <> 0 OR f.cv <> 0 OR f.aj IS NOT NULL OR f.hv IS NOT NULL
   ORDER BY 1, 2;
$$;
