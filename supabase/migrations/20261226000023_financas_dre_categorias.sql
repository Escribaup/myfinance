-- =============================================================================
-- 0023 — DRE por categorias, no formato da NBC TG 51 (CPC 51 / IFRS 18)
--  Resultado operacional + investimentos = antes de financiamento e tributos;
--  menos financiamentos e imposto de renda = resultado líquido.
--  • Só receitas e despesas (contas 4 e 5), por competência. Amortização de dívida, aplicações e
--    resgates são contas patrimoniais e não entram; a amortização do período vem só como nota.
--  • Diferença assumida em relação à norma: a distribuição de lucros fica no operacional.
-- O resultado líquido é o mesmo de financas.dre, que continua existindo. Nenhum dado é alterado.
--
-- DOWN:
--   DROP FUNCTION financas.dre_categorias(uuid, date, date, boolean);
--   DROP FUNCTION financas._categoria_dre(text, text);
-- =============================================================================

CREATE FUNCTION financas._categoria_dre(p_codigo text, p_atividade text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT CASE
    WHEN p_codigo IN ('5.09.1.01','5.09.1.02','5.09.1.03')              THEN 'tributos'      -- IRPF, carnê-leão, IR de aplicações
    WHEN p_codigo LIKE '5.10.%' OR p_atividade = 'financiamento'        THEN 'financiamento' -- juros, encargos, correção, seguros da dívida
    WHEN p_codigo IN ('4.02.1.01','4.02.1.02','4.03.1.01')              THEN 'investimento'  -- rendimentos, dividendos/JCP, aluguéis
    ELSE 'operacional' END;
$$;

-- tipo: 'conta' (nivel 2 a 4 do plano), 'classe' (total de receitas ou de despesas da categoria),
--       'categoria' (saldo da categoria), 'resultado' (AF = antes de financiamento e tributos; RL = líquido)
--       e 'nota' (AMORT = amortização de financiamento paga, fora do resultado).
-- valor: receitas positivas, despesas negativas. mes é nulo quando p_mensal = false.
CREATE FUNCTION financas.dre_categorias(p_familia uuid, p_inicio date, p_fim date, p_mensal boolean DEFAULT true)
RETURNS TABLE (mes date, categoria text, classe text, tipo text, nivel int, codigo text, nome text, valor numeric)
LANGUAGE sql STABLE SET search_path = '' SET statement_timeout = '25s' AS $$
  WITH mov AS MATERIALIZED (
    SELECT CASE WHEN p_mensal THEN date_trunc('month', l.data_competencia)::date END AS mes, c.id AS conta_id,
           financas._categoria_dre(c.codigo, k.atividade) AS cat, c.classe::text AS classe, sum(p.credito - p.debito) AS v
      FROM financas.partidas p
      JOIN financas.lancamentos l ON l.id = p.lancamento_id
      JOIN financas.contas c ON c.id = p.conta_id AND c.classe IN ('receita','despesa')
      LEFT JOIN financas.categorias k ON k.id = c.categoria_id
     WHERE p.familia_id = p_familia AND l.data_competencia BETWEEN p_inicio AND p_fim
     GROUP BY 1, 2, 3, 4
  ), periodos AS (
    SELECT DISTINCT mov.mes FROM mov
  )
  SELECT m.mes, m.cat, m.classe, 'conta', a.nivel::int, a.codigo, a.nome, sum(m.v)
    FROM mov m JOIN financas.v_contas_arvore t ON t.conta_id = m.conta_id
    JOIN financas.contas a ON a.id = t.ancestral_id AND a.nivel >= 2
   GROUP BY 1, 2, 3, 5, 6, 7 HAVING sum(m.v) <> 0
  UNION ALL
  SELECT m.mes, m.cat, m.classe, 'classe', 1, NULL, NULL, sum(m.v) FROM mov m GROUP BY 1, 2, 3
  UNION ALL
  SELECT p.mes, x.cat, NULL, 'categoria', 0, NULL, NULL, coalesce(sum(m.v), 0)
    FROM periodos p CROSS JOIN (VALUES ('operacional'),('investimento'),('financiamento'),('tributos')) x(cat)
    LEFT JOIN mov m ON m.cat = x.cat AND m.mes IS NOT DISTINCT FROM p.mes GROUP BY 1, 2
  UNION ALL
  SELECT m.mes, NULL, NULL, 'resultado', 0, 'AF', 'Resultado antes de financiamento e imposto de renda',
         coalesce(sum(m.v) FILTER (WHERE m.cat IN ('operacional','investimento')), 0) FROM mov m GROUP BY 1
  UNION ALL
  SELECT m.mes, NULL, NULL, 'resultado', 0, 'RL', 'Resultado líquido', sum(m.v) FROM mov m GROUP BY 1
  UNION ALL
  SELECT CASE WHEN p_mensal THEN date_trunc('month', l.data_competencia)::date END, 'financiamento', NULL, 'nota', 0,
         'AMORT', 'Amortização de financiamento (fora do resultado)', -sum(p.debito)
    FROM financas.partidas p
    JOIN financas.lancamentos l ON l.id = p.lancamento_id AND l.tipo = 'normal' AND NOT l.estornado AND l.estorno_de IS NULL
    JOIN financas.contas c ON c.id = p.conta_id
    JOIN financas.categorias k ON k.id = c.categoria_id AND k.codigo = 'P.3.2.02'
   WHERE p.familia_id = p_familia AND p.debito > 0 AND l.data_competencia BETWEEN p_inicio AND p_fim
   GROUP BY 1
  ORDER BY 1, 2, 3, 6;
$$;
REVOKE EXECUTE ON FUNCTION financas._categoria_dre(text, text), financas.dre_categorias(uuid, date, date, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION financas._categoria_dre(text, text), financas.dre_categorias(uuid, date, date, boolean) TO authenticated, service_role;
