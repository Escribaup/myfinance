-- =============================================================================
-- 0017 — Projeção do fluxo de caixa para os próximos 12 meses, com ajuste manual
--  • projecao_caixa: previsto por mês e categoria = histórico ou ajuste do usuário,
--    nunca menor que o já comprometido (faturas em aberto, inclusive parcelas).
--  • fluxo_caixa e fluxo_caixa_resumo passam a incluir a projeção.
--  • ajustar_projecao: grava ou remove o valor do usuário (tabela orcamentos, já existente).
-- Não altera lançamentos, partidas nem saldos.
--
-- DOWN (nesta ordem):
--   recriar financas.fluxo_caixa com o corpo da migration 0003
--   recriar financas.fluxo_caixa_resumo com o corpo da migration 0016
--   DROP FUNCTION financas.ajustar_projecao(uuid,uuid,date,numeric,date);
--   DROP FUNCTION financas.projecao_caixa(uuid,date,date);
--   (os ajustes gravados em financas.orcamentos permanecem e deixam de ter efeito no fluxo)
-- =============================================================================

-- Base do histórico: meses desde o início da contabilidade (até 12). O mês corrente entra na base a
-- partir do dia 20; antes disso ele ainda é projetado pelo que falta.
--  • receitas (4.x): média mensal do que entrou no caixa;
--  • despesas (5.x): média mensal do consumo à vista, por conta ou cartão (fica de fora o que não
--    passa pelo caixa);
--  • parcelas do cartão: as já contratadas + as de novas compras parceladas, supondo que a média mensal
--    de compras parceladas da base se repete a partir do mês que vem, com os mesmos prazos;
--  • patrimoniais (P.x): só o que se repete em todos os meses da base com variação de até 10%.
CREATE FUNCTION financas.projecao_caixa(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (mes date, categoria_id uuid, historico numeric, comprometido numeric, ajuste numeric,
               previsto numeric, complemento numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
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
  ), caixa AS (
    SELECT d.categoria_id, k.codigo, d.mes, sum(d.valor) AS v
      FROM base, financas.fluxo_caixa_detalhe(p_familia, base.b0, base.b1f) d
      JOIN financas.categorias k ON k.id = d.categoria_id
     WHERE d.natureza = 'realizado' AND k.papel IS NULL AND k.codigo NOT LIKE '5.%'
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
       AND EXISTS (SELECT 1 FROM financas.partidas q JOIN financas.contas cq ON cq.id = q.conta_id
                    WHERE q.lancamento_id = l.id AND cq.subtipo IN ('disponivel','cartao'))
       AND NOT EXISTS (SELECT 1 FROM financas.parcelas pa WHERE pa.lancamento_id = l.id AND pa.total_parcelas > 1)
     GROUP BY 1 HAVING sum(p.debito - p.credito) > 0
  ), prazo AS (   -- parcelas das compras da base, pela distância em meses entre a compra e o vencimento
    SELECT ((extract(year FROM f.data_vencimento) - extract(year FROM l.data_competencia)) * 12
            + extract(month FROM f.data_vencimento) - extract(month FROM l.data_competencia))::int AS k,
           sum(pa.valor) / max(base.n) AS v
      FROM base
      JOIN financas.lancamentos l ON l.familia_id = p_familia AND l.data_competencia BETWEEN base.b0 AND base.b1f
      JOIN financas.parcelas pa ON pa.lancamento_id = l.id AND pa.total_parcelas > 1
      JOIN financas.faturas f ON f.id = pa.fatura_id
     WHERE l.tipo <> 'abertura' AND NOT l.estornado AND l.estorno_de IS NULL
     GROUP BY 1
  ), novas AS (
    SELECT m.mes, k.id AS categoria_id, -sum(z.v) AS v
      FROM meses m CROSS JOIN h
      JOIN prazo z ON z.k >= 0 AND (m.mes - make_interval(months => z.k))::date > h.atual
      JOIN financas.categorias k ON k.familia_id = p_familia AND k.papel = 'cartao_parcelas'
     GROUP BY 1, 2
  ), comp AS (   -- realizado no mês + faturas em aberto
    SELECT d.mes, d.categoria_id, sum(d.valor) AS v
      FROM par, financas.fluxo_caixa_detalhe(p_familia, greatest(par.m0, date_trunc('month', p_inicio)::date),
             (least(par.m1, date_trunc('month', p_fim)::date) + interval '1 month - 1 day')::date) d
     WHERE d.categoria_id IS NOT NULL GROUP BY 1, 2
  ), grade AS (
    SELECT m.mes, x.categoria_id FROM meses m
     CROSS JOIN (SELECT hist.categoria_id FROM hist UNION SELECT comp.categoria_id FROM comp
                 UNION SELECT novas.categoria_id FROM novas) x
    UNION
    SELECT o.mes, o.categoria_id FROM financas.orcamentos o JOIN meses m ON m.mes = o.mes WHERE o.familia_id = p_familia
  ), r AS (
    SELECT g.mes, g.categoria_id, e.hv, round(coalesce(comp.v, 0), 2) AS cv, o.valor AS aj,
           coalesce(o.valor, e.hv, 0) AS alvo
      FROM grade g
      LEFT JOIN hist ON hist.categoria_id = g.categoria_id
      LEFT JOIN novas ON novas.categoria_id = g.categoria_id AND novas.mes = g.mes
      LEFT JOIN comp ON comp.categoria_id = g.categoria_id AND comp.mes = g.mes
      LEFT JOIN financas.orcamentos o ON o.familia_id = p_familia AND o.categoria_id = g.categoria_id AND o.mes = g.mes
      CROSS JOIN LATERAL (SELECT CASE WHEN novas.v IS NOT NULL THEN round(coalesce(comp.v, 0), 2) + round(novas.v, 2)
                                      ELSE round(hist.v, 2) END AS hv) e
  ), f AS (
    SELECT r.*, CASE WHEN alvo < 0 THEN least(alvo, cv) WHEN alvo > 0 THEN greatest(alvo, cv) ELSE cv END AS fv FROM r
  )
  SELECT f.mes, f.categoria_id, coalesce(f.hv, 0), f.cv, f.aj, f.fv, f.fv - f.cv
    FROM f WHERE f.fv <> 0 OR f.cv <> 0 OR f.aj IS NOT NULL OR f.hv IS NOT NULL
   ORDER BY 1, 2;
$$;

-- Ajuste do usuário. Valor com sinal (entrada +, saída −) e total do mês na categoria; NULL volta ao histórico.
-- p_ate repete o valor até aquele mês. Devolve quantos meses foram alterados.
CREATE FUNCTION financas.ajustar_projecao(p_familia uuid, p_categoria uuid, p_mes date, p_valor numeric, p_ate date DEFAULT NULL)
RETURNS int LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_ini date := date_trunc('month', p_mes)::date; v_fim date := date_trunc('month', coalesce(p_ate, p_mes))::date;
        v_atual date := date_trunc('month', financas.hoje())::date; v_n int; v_cod text;
BEGIN
  IF NOT financas.pode_editar(p_familia) THEN RAISE EXCEPTION 'Sem permissão para editar esta família'; END IF;
  SELECT codigo INTO v_cod FROM financas.categorias
   WHERE id = p_categoria AND familia_id = p_familia AND nivel = 3 AND papel IS DISTINCT FROM 'transferencia';
  IF NOT FOUND THEN RAISE EXCEPTION 'Categoria inválida para projeção'; END IF;
  IF v_ini < v_atual THEN RAISE EXCEPTION 'Só é possível ajustar o mês atual e os próximos'; END IF;
  IF v_fim < v_ini OR v_fim > v_atual + interval '12 months' THEN RAISE EXCEPTION 'A projeção vai até 12 meses à frente'; END IF;
  IF (v_cod LIKE '4.%' AND p_valor < 0) OR (v_cod LIKE '5.%' AND p_valor > 0) THEN
    RAISE EXCEPTION 'Receita deve ser positiva e despesa, negativa';
  END IF;
  IF p_valor IS NULL THEN
    DELETE FROM financas.orcamentos WHERE familia_id = p_familia AND categoria_id = p_categoria AND mes BETWEEN v_ini AND v_fim;
  ELSE
    INSERT INTO financas.orcamentos (familia_id, mes, categoria_id, valor)
    SELECT p_familia, g::date, p_categoria, round(p_valor, 2) FROM generate_series(v_ini, v_fim, interval '1 month') g
    ON CONFLICT (familia_id, mes, categoria_id) DO UPDATE SET valor = EXCLUDED.valor;
  END IF;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END $$;

CREATE OR REPLACE FUNCTION financas.fluxo_caixa(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (mes date, natureza text, nivel int, grupo text, subgrupo text, categoria text,
               categoria_id uuid, entradas numeric, saidas numeric, liquido numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH d AS (
    SELECT d.mes, d.natureza, d.valor, k3.id AS cat_id, k3.nome AS cat, k2.nome AS sub, k1.nome AS grp,
           k1.ordem AS o1, k2.ordem AS o2, k3.ordem AS o3
      FROM (SELECT x.mes, x.natureza, x.valor, x.categoria_id FROM financas.fluxo_caixa_detalhe(p_familia, p_inicio, p_fim) x
            UNION ALL
            SELECT p.mes, 'previsto', p.complemento, p.categoria_id
              FROM financas.projecao_caixa(p_familia, p_inicio, p_fim) p WHERE p.complemento <> 0) d
      LEFT JOIN financas.categorias k3 ON k3.id = d.categoria_id
      LEFT JOIN financas.categorias k2 ON k2.id = k3.pai_id
      LEFT JOIN financas.categorias k1 ON k1.id = k2.pai_id
  )
  SELECT mes, natureza,
         CASE WHEN grouping(grp) = 1 THEN 0 WHEN grouping(sub) = 1 THEN 1 WHEN grouping(cat) = 1 THEN 2 ELSE 3 END,
         grp, sub, cat, CASE WHEN grouping(cat) = 0 THEN max(cat_id::text)::uuid END,
         round(sum(valor) FILTER (WHERE valor > 0), 2),
         round(-sum(valor) FILTER (WHERE valor < 0), 2),
         round(sum(valor), 2)
    FROM d
   GROUP BY GROUPING SETS ((mes, natureza), (mes, natureza, grp), (mes, natureza, grp, sub),
                           (mes, natureza, grp, sub, cat))
   ORDER BY mes, natureza, min(o1) NULLS FIRST, grp NULLS FIRST, min(o2) NULLS FIRST, sub NULLS FIRST, cat NULLS FIRST;
$$;

CREATE OR REPLACE FUNCTION financas.fluxo_caixa_resumo(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (mes date, saldo_inicial numeric, entradas numeric, saidas numeric, liquido numeric,
               saldo_final numeric, projetado boolean)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH lim AS (
    SELECT date_trunc('month', p_inicio)::date AS ini,
           (date_trunc('month', p_fim) + interval '1 month - 1 day')::date AS fim
  ), meses AS (
    SELECT g::date AS mes FROM lim, generate_series(lim.ini, lim.fim, interval '1 month') g
  ), det AS (
    -- 24 meses antes: previsões ainda em aberto que caem antes do período exibido
    SELECT d.*, coalesce(k.papel = 'transferencia', false) AS transf
      FROM lim, financas.fluxo_caixa_detalhe(p_familia, (lim.ini - interval '24 months')::date, lim.fim) d
      LEFT JOIN financas.categorias k ON k.id = d.categoria_id
    UNION ALL   -- projeção: o que falta, em cada categoria, para chegar ao previsto do mês
    SELECT p.mes, 'previsto', p.mes, NULL, NULL, NULL, p.categoria_id, p.complemento, false
      FROM lim, financas.projecao_caixa(p_familia, financas.hoje(), lim.fim) p WHERE p.complemento <> 0
  ), mov AS (
    SELECT d.mes, d.natureza, sum(d.valor) AS v
      FROM det d, lim WHERE d.mes >= lim.ini
     GROUP BY d.mes, d.natureza, CASE WHEN d.transf THEN 'T' WHEN d.natureza = 'previsto' THEN coalesce('F' || d.fatura_id, 'C' || d.categoria_id) ELSE 'L' || d.lancamento_id END
  ), tot AS (
    SELECT m.mes, coalesce(sum(v) FILTER (WHERE v > 0), 0) AS e, coalesce(-sum(v) FILTER (WHERE v < 0), 0) AS s,
           coalesce(bool_or(mov.natureza = 'previsto'), false) AS prev
      FROM meses m LEFT JOIN mov ON mov.mes = m.mes GROUP BY m.mes
  ), ab AS (
    SELECT date_trunc('month', l.data_pagamento)::date AS mes, sum(p.debito - p.credito) AS v
      FROM financas.lancamentos l
      JOIN financas.partidas p ON p.lancamento_id = l.id
      JOIN financas.contas c ON c.id = p.conta_id AND c.subtipo = 'disponivel'
     WHERE l.familia_id = p_familia AND l.tipo = 'abertura'
     GROUP BY 1
  ), base AS (
    SELECT financas.saldo_disponivel(p_familia, lim.ini - 1)
           + coalesce((SELECT sum(d.valor) FROM det d WHERE d.natureza = 'previsto' AND d.mes < lim.ini), 0) AS v,
           EXISTS (SELECT 1 FROM det d WHERE d.natureza = 'previsto' AND d.mes < lim.ini) AS prev
      FROM lim
  ), ac AS (
    SELECT t.*, base.v + sum(coalesce(ab.v, 0) + t.e - t.s) OVER (ORDER BY t.mes) AS final,
           base.prev OR bool_or(t.prev) OVER (ORDER BY t.mes) AS proj
      FROM tot t CROSS JOIN base LEFT JOIN ab ON ab.mes = t.mes
  )
  SELECT ac.mes, round(ac.final - ac.e + ac.s, 2), round(ac.e, 2), round(ac.s, 2), round(ac.e - ac.s, 2),
         round(ac.final, 2), ac.proj
    FROM ac ORDER BY ac.mes;
$$;

REVOKE EXECUTE ON FUNCTION financas.projecao_caixa(uuid,date,date), financas.ajustar_projecao(uuid,uuid,date,numeric,date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION financas.projecao_caixa(uuid,date,date), financas.ajustar_projecao(uuid,uuid,date,numeric,date) TO authenticated, service_role;
