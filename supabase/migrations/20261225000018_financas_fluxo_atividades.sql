-- =============================================================================
-- 0018 — Fluxo de caixa por atividade: operacional, investimentos e financiamentos
--  • categorias.atividade: exceção escolhida para uma categoria; NULL = regra padrão abaixo.
--  • fluxo_caixa_atividades: atividade → entradas/saídas → grupo → categoria, por mês.
--    Saldo inicial + operacional + investimentos + financiamentos = saldo final (fluxo_caixa_resumo).
-- Não altera lançamentos, partidas, saldos nem as funções existentes.
--
-- DOWN (nesta ordem):
--   DROP FUNCTION financas.fluxo_caixa_atividades(uuid,date,date);
--   ALTER TABLE financas.categorias DROP COLUMN atividade;
-- =============================================================================

ALTER TABLE financas.categorias ADD COLUMN atividade text
  CONSTRAINT categorias_atividade_ck CHECK (atividade IN ('operacional','investimento','financiamento'));
COMMENT ON COLUMN financas.categorias.atividade IS 'Atividade no fluxo de caixa; NULL segue a regra padrão de fluxo_caixa_atividades';

-- A parcela do financiamento imobiliário fica inteira em financiamentos (seguros MIP e DFI)
UPDATE financas.categorias SET atividade = 'financiamento'
 WHERE nivel = 3 AND codigo LIKE '5.11.%' AND nome ILIKE 'Seguros do financiamento%';

-- Regra padrão:
--  • financiamento: cartão (parcelas e rotativo), empréstimos, financiamentos e os juros deles;
--  • investimento: aplicações, resgates, rendimentos, bens e valores emprestados a terceiros;
--  • operacional: todo o resto (receitas e gastos do dia a dia).
-- Entradas e saídas: receita é sempre entrada; despesa e cartão, sempre saída (estornos e devoluções
-- reduzem a própria linha); nas demais, vale o sinal de cada movimento (resgate × aplicação).
CREATE FUNCTION financas.fluxo_caixa_atividades(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (mes date, natureza text, nivel int, atividade text, sentido text, grupo text, categoria text,
               categoria_id uuid, valor numeric, ordem text)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH d AS (
    SELECT x.mes, x.natureza, x.valor, x.categoria_id FROM financas.fluxo_caixa_detalhe(p_familia, p_inicio, p_fim) x
    UNION ALL
    SELECT p.mes, 'previsto', p.complemento, p.categoria_id
      FROM financas.projecao_caixa(p_familia, p_inicio, p_fim) p WHERE p.complemento <> 0
  ), c AS (
    SELECT k3.id, k3.codigo, k3.nome, k1.nome AS n1, k1.codigo AS c1, k2.nome AS n2, k2.codigo AS c2,
           coalesce(k3.papel LIKE 'cartao%', false) AS cartao,
           CASE WHEN k3.papel = 'transferencia' THEN 'interna'
                ELSE coalesce(k3.atividade,
                  CASE WHEN k3.codigo LIKE 'P.3.%' OR k3.codigo IN ('5.10.1.01','5.10.1.04') THEN 'financiamento'
                       WHEN k3.codigo LIKE 'P.1.%' OR k3.codigo LIKE 'P.2.%'
                         OR k3.codigo IN ('P.4.1.02','4.02.1.01','4.02.1.02') THEN 'investimento'
                       ELSE 'operacional' END) END AS atv
      FROM financas.categorias k3
      JOIN financas.categorias k2 ON k2.id = k3.pai_id
      JOIN financas.categorias k1 ON k1.id = k2.pai_id
     WHERE k3.familia_id = p_familia AND k3.nivel = 3
  ), s AS (
    SELECT d.mes, d.natureza, d.categoria_id, coalesce(c.atv, 'operacional') AS atv,
           CASE WHEN c.codigo LIKE '4.%' THEN 'entradas'
                WHEN c.codigo LIKE '5.%' OR c.cartao THEN 'saidas'
                WHEN d.valor > 0 THEN 'entradas' ELSE 'saidas' END AS sen, sum(d.valor) AS v
      FROM d LEFT JOIN c ON c.id = d.categoria_id
     GROUP BY 1, 2, 3, 4, 5
  ), a AS (   -- centavos do rateio de faturas: a diferença fica na maior linha, para tudo somar exato
    SELECT s.*, round(v, 2) AS r, round(sum(v) OVER w, 2) - sum(round(v, 2)) OVER w AS resto,
           row_number() OVER (PARTITION BY mes, natureza ORDER BY abs(v) DESC, categoria_id, sen) AS pos
      FROM s WINDOW w AS (PARTITION BY mes, natureza)
  ), t AS (
    SELECT a.mes, a.natureza, a.categoria_id, a.atv, a.sen, a.r + CASE WHEN a.pos = 1 THEN a.resto ELSE 0 END AS v,
           CASE WHEN c.codigo = 'P.4.1.03' THEN 'Gastos anteriores ao início do controle' ELSE coalesce(c.nome, 'Sem categoria') END AS cat,
           CASE WHEN c.codigo = 'P.4.1.02' THEN 'Empréstimos a terceiros'
                WHEN c.codigo = 'P.4.1.03' THEN 'Outras despesas'
                WHEN c.codigo = '5.10.1.01' THEN 'Cartões de crédito'
                WHEN c.codigo LIKE '5.%' AND a.atv = 'financiamento' THEN 'Empréstimos e financiamentos'
                WHEN c.codigo LIKE '4.%' AND a.atv = 'investimento' THEN 'Aplicações e resgates'
                WHEN c.codigo LIKE 'P.%' THEN c.n2 ELSE coalesce(c.n1, 'Sem categoria') END AS grp,
           CASE a.atv WHEN 'operacional' THEN '1' WHEN 'investimento' THEN '2' WHEN 'financiamento' THEN '3' ELSE '4' END AS o1,
           CASE a.sen WHEN 'entradas' THEN '1' ELSE '2' END AS o2, coalesce(c.codigo, 'Z') AS cod,
           CASE WHEN c.codigo = 'P.4.1.03' THEN '5.12'
                WHEN c.codigo = '5.10.1.01' THEN 'P.3.1'
                WHEN c.codigo LIKE '5.%' AND a.atv = 'financiamento' THEN 'P.3.2'
                WHEN c.codigo LIKE '4.%' AND a.atv = 'investimento' THEN 'P.1.1'
                WHEN c.codigo LIKE 'P.%' THEN c.c2 ELSE coalesce(c.c1, 'Z') END AS og
      FROM a LEFT JOIN c ON c.id = a.categoria_id
  )
  SELECT mes, natureza,
         CASE WHEN grouping(sen) = 1 THEN 0 WHEN grouping(grp) = 1 THEN 1 WHEN grouping(cat) = 1 THEN 2 ELSE 3 END,
         atv, sen, grp, cat, categoria_id, sum(v),
         o1 || coalesce('|' || o2, '') || coalesce('|' || og, '') || coalesce('|' || cod, '')
    FROM t
   GROUP BY GROUPING SETS ((mes, natureza, atv, o1), (mes, natureza, atv, o1, sen, o2),
                           (mes, natureza, atv, o1, sen, o2, grp, og),
                           (mes, natureza, atv, o1, sen, o2, grp, og, cat, cod, categoria_id))
  -- transferências entre contas próprias só aparecem quando não se anulam no mês
  HAVING atv <> 'interna' OR (grouping(sen) = 1 AND sum(v) <> 0)
   ORDER BY mes, natureza, 10;
$$;

REVOKE EXECUTE ON FUNCTION financas.fluxo_caixa_atividades(uuid,date,date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION financas.fluxo_caixa_atividades(uuid,date,date) TO authenticated, service_role;
