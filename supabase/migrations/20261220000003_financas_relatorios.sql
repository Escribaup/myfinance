-- =============================================================================
-- Finanças Julio — 0003 · Relatórios: razão, saldos, balanço, DRE, faturas, fluxo
-- Regra de datas:
--   Balanço / DRE / Razão → data_competencia
--   Fluxo de caixa        → data_pagamento (partidas em contas 'disponivel')
-- Todas as views: security_invoker (RLS do usuário vale).
-- =============================================================================

-- Caminho hierárquico de cada conta (ancestrais) — base das agregações
CREATE VIEW financas.v_contas_arvore WITH (security_invoker = true) AS
WITH RECURSIVE a AS (
  SELECT c.id AS conta_id, c.id AS ancestral_id, c.nivel::int AS nivel_ancestral
    FROM financas.contas c
  UNION ALL
  SELECT a.conta_id, p.pai_id, p.nivel - 1
    FROM a JOIN financas.contas p ON p.id = a.ancestral_id
   WHERE p.pai_id IS NOT NULL
)
SELECT conta_id, ancestral_id, nivel_ancestral FROM a;

-- Razão: partidas com saldo acumulado por conta (natureza da conta)
CREATE VIEW financas.v_razao WITH (security_invoker = true) AS
SELECT p.id AS partida_id, p.familia_id, p.conta_id, c.codigo, c.nome AS conta_nome,
       l.id AS lancamento_id, l.numero, l.tipo, l.data_competencia, l.data_pagamento,
       l.descricao, p.historico, p.debito, p.credito, l.estornado, l.estorno_de, l.fatura_id,
       sum(CASE WHEN c.natureza = 'D' THEN p.debito - p.credito ELSE p.credito - p.debito END)
         OVER (PARTITION BY p.conta_id ORDER BY l.data_competencia, l.numero, p.id) AS saldo_acumulado
  FROM financas.partidas p
  JOIN financas.lancamentos l ON l.id = p.lancamento_id
  JOIN financas.contas c ON c.id = p.conta_id;

-- Saldos por conta (todas as contas, inclusive sintéticas) até uma data
CREATE OR REPLACE FUNCTION financas.saldos(p_familia uuid, p_data date)
RETURNS TABLE (conta_id uuid, codigo text, nome text, classe financas.classe_conta, nivel smallint,
               analitica boolean, subtipo financas.subtipo_conta, grupo_balanco financas.grupo_balanco, saldo numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH mov AS (
    SELECT p.conta_id, sum(p.debito - p.credito) AS dc
      FROM financas.partidas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
     WHERE p.familia_id = p_familia AND l.data_competencia <= p_data
     GROUP BY p.conta_id
  ), agg AS (
    SELECT t.ancestral_id, sum(m.dc) AS dc
      FROM mov m JOIN financas.v_contas_arvore t ON t.conta_id = m.conta_id
     GROUP BY t.ancestral_id
  )
  SELECT c.id, c.codigo, c.nome, c.classe, c.nivel, c.analitica, c.subtipo, c.grupo_balanco,
         coalesce(CASE WHEN c.natureza = 'D' THEN a.dc ELSE -a.dc END, 0)
    FROM financas.contas c LEFT JOIN agg a ON a.ancestral_id = c.id
   WHERE c.familia_id = p_familia
   ORDER BY c.codigo;
$$;

-- Balanço patrimonial em uma data. Inclui no PL a linha "Resultado acumulado"
-- (receitas − despesas ainda não transferidas ao PL) e a linha de verificação.
CREATE OR REPLACE FUNCTION financas.balanco(p_familia uuid, p_data date)
RETURNS TABLE (ordem int, secao text, codigo text, nome text, nivel smallint, valor numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH s AS (SELECT * FROM financas.saldos(p_familia, p_data)),
  res AS (
    SELECT coalesce(sum(CASE WHEN classe = 'receita' THEN saldo ELSE -saldo END),0) AS v
      FROM s WHERE nivel = 1 AND classe IN ('receita','despesa')
  ),
  tot AS (
    SELECT (SELECT coalesce(sum(saldo),0) FROM s WHERE nivel = 1 AND classe = 'ativo')   AS ativo,
           (SELECT coalesce(sum(saldo),0) FROM s WHERE nivel = 1 AND classe = 'passivo') AS passivo,
           (SELECT coalesce(sum(saldo),0) FROM s WHERE nivel = 1 AND classe = 'pl') + (SELECT v FROM res) AS pl
  )
  SELECT 1, 'ATIVO', codigo, nome, nivel, saldo FROM s WHERE classe = 'ativo'
  UNION ALL SELECT 2, 'PASSIVO', codigo, nome, nivel, saldo FROM s WHERE classe = 'passivo'
  UNION ALL SELECT 3, 'PATRIMÔNIO LÍQUIDO', codigo, nome, nivel,
                   CASE WHEN nivel = 1 THEN saldo + (SELECT v FROM res) ELSE saldo END
              FROM s WHERE classe = 'pl'
  UNION ALL SELECT 3, 'PATRIMÔNIO LÍQUIDO', '3.9', 'Resultado acumulado (não transferido)', 2::smallint, (SELECT v FROM res)
  UNION ALL SELECT 9, 'TOTAIS', 'T.A', 'Total do Ativo', 0::smallint, ativo FROM tot
  UNION ALL SELECT 9, 'TOTAIS', 'T.P', 'Total do Passivo', 0::smallint, passivo FROM tot
  UNION ALL SELECT 9, 'TOTAIS', 'T.PL', 'Total do Patrimônio Líquido', 0::smallint, pl FROM tot
  UNION ALL SELECT 9, 'TOTAIS', 'T.CHK', 'Diferença Ativo − (Passivo + PL)', 0::smallint, ativo - passivo - pl FROM tot
  ORDER BY 1, 3;
$$;

-- DRE por competência no período
CREATE OR REPLACE FUNCTION financas.dre(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (codigo text, nome text, classe financas.classe_conta, nivel smallint, valor numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH mov AS (
    SELECT p.conta_id, sum(p.debito - p.credito) AS dc
      FROM financas.partidas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
     WHERE p.familia_id = p_familia AND l.data_competencia BETWEEN p_inicio AND p_fim
     GROUP BY p.conta_id
  ), agg AS (
    SELECT t.ancestral_id, sum(m.dc) AS dc
      FROM mov m JOIN financas.v_contas_arvore t ON t.conta_id = m.conta_id GROUP BY 1
  )
  SELECT c.codigo, c.nome, c.classe, c.nivel,
         CASE WHEN c.natureza = 'D' THEN a.dc ELSE -a.dc END
    FROM financas.contas c JOIN agg a ON a.ancestral_id = c.id
   WHERE c.familia_id = p_familia AND c.classe IN ('receita','despesa') AND a.dc <> 0
  UNION ALL
  SELECT 'R', 'Resultado do período', NULL, 0::smallint,
         coalesce(-sum(m.dc) FILTER (WHERE c.classe IN ('receita','despesa')), 0)
    FROM mov m JOIN financas.contas c ON c.id = m.conta_id
  ORDER BY 1;
$$;

-- Faturas com situação
CREATE VIEW financas.v_faturas WITH (security_invoker = true) AS
SELECT f.*, c.nome AS cartao_nome, c.limite,
       CASE
         WHEN f.rolado                                       THEN 'rolada_rotativo'
         WHEN f.total_pago > 0 AND f.saldo_aberto <= 0       THEN 'paga'
         WHEN financas.hoje() < f.data_fechamento            THEN 'aberta'
         WHEN f.total_fatura <= 0                            THEN 'sem_saldo'
         WHEN f.total_pago > 0                               THEN 'paga_parcial'
         WHEN financas.hoje() <= f.data_vencimento           THEN 'fechada'
         ELSE 'vencida'
       END AS situacao
  FROM financas.v_faturas_base f JOIN financas.cartoes c ON c.id = f.cartao_id;

-- Itens da fatura (drill-down): parcelas + encargos/descontos/estornos
CREATE VIEW financas.v_fatura_itens WITH (security_invoker = true) AS
SELECT pa.fatura_id, pa.familia_id, 'parcela'::text AS origem, l.id AS lancamento_id,
       l.data_competencia AS data, l.descricao, pa.numero, pa.total_parcelas, pa.antecipada,
       pa.valor, pa.id AS parcela_id
  FROM financas.parcelas pa JOIN financas.lancamentos l ON l.id = pa.lancamento_id
UNION ALL
SELECT l.fatura_id, l.familia_id, l.tipo::text, l.id, l.data_competencia, l.descricao, NULL, NULL, NULL,
       sum(p.credito - p.debito), NULL
  FROM financas.lancamentos l
  JOIN financas.faturas f ON f.id = l.fatura_id
  JOIN financas.cartoes c ON c.id = f.cartao_id
  JOIN financas.partidas p ON p.lancamento_id = l.id AND p.conta_id = c.conta_id
 WHERE l.tipo IN ('encargo_cartao','antecipacao','estorno')
   AND NOT EXISTS (SELECT 1 FROM financas.lancamentos o WHERE o.id = l.estorno_de AND o.tipo = 'pagamento_fatura')
 GROUP BY l.fatura_id, l.familia_id, l.tipo, l.id, l.data_competencia, l.descricao;

-- Composição classificada da fatura (base do rateio do pagamento no fluxo):
--   parcela de compra em N>1 vezes → categoria papel 'cartao_parcelas'
--   compra à vista                 → categoria da conta debitada na compra
--   encargo/desconto/estorno       → categoria da contrapartida
--   saldo anterior (rotativo)      → categoria papel 'cartao_rotativo'
CREATE VIEW financas.v_fatura_composicao WITH (security_invoker = true) AS
SELECT pa.fatura_id, pa.familia_id, pa.lancamento_id,
       CASE WHEN pa.total_parcelas > 1
            THEN (SELECT id FROM financas.categorias k WHERE k.familia_id = pa.familia_id AND k.papel = 'cartao_parcelas')
            ELSE cd.categoria_id END AS categoria_id,
       pa.valor * pd.debito / sum(pd.debito) OVER (PARTITION BY pa.id) AS valor
  FROM financas.parcelas pa
  JOIN financas.partidas pd ON pd.lancamento_id = pa.lancamento_id AND pd.debito > 0
  JOIN financas.contas cd ON cd.id = pd.conta_id
UNION ALL
SELECT l.fatura_id, l.familia_id, l.id, cc.categoria_id,
       (p.debito - p.credito)   -- contrapartida: D despesa (encargo) ⇒ +, C receita/bem (desconto, estorno) ⇒ −
  FROM financas.lancamentos l
  JOIN financas.faturas f ON f.id = l.fatura_id
  JOIN financas.cartoes c ON c.id = f.cartao_id
  JOIN financas.partidas p ON p.lancamento_id = l.id AND p.conta_id <> c.conta_id
  JOIN financas.contas cc ON cc.id = p.conta_id
 WHERE l.tipo IN ('encargo_cartao','antecipacao','estorno')
   AND NOT EXISTS (SELECT 1 FROM financas.lancamentos o WHERE o.id = l.estorno_de AND o.tipo = 'pagamento_fatura')
UNION ALL
SELECT f.id, f.familia_id, NULL,
       (SELECT id FROM financas.categorias k WHERE k.familia_id = f.familia_id AND k.papel = 'cartao_rotativo'),
       f.saldo_anterior
  FROM financas.v_faturas_base f WHERE f.saldo_anterior <> 0;

-- ---------------------------------------------------------------------------
-- Fluxo de caixa (método direto), detalhado até o lançamento.
-- natureza: 'realizado' (data_pagamento no período, partidas em disponível)
--           'previsto'  (saldo em aberto de faturas com vencimento no período)
-- valor > 0 entrada; < 0 saída.
-- Caixa de cada lançamento = Σ(D−C) nas contas disponíveis; como o lançamento
-- é balanceado, cada contrapartida não-disponível contribui com (C−D).
-- Contrapartida em cartão (pagamento de fatura) é rateada pela composição.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.fluxo_caixa_detalhe(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (mes date, natureza text, data date, lancamento_id uuid, fatura_id uuid, descricao text,
               categoria_id uuid, valor numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH caixa AS (   -- lançamentos que movimentam disponível no período
    SELECT l.id, l.data_pagamento, l.descricao, l.fatura_id, l.tipo, l.liquidacao_de
      FROM financas.lancamentos l
     WHERE l.familia_id = p_familia AND l.tipo <> 'abertura'
       AND l.data_pagamento BETWEEN p_inicio AND p_fim
       AND EXISTS (SELECT 1 FROM financas.partidas p JOIN financas.contas c ON c.id = p.conta_id
                    WHERE p.lancamento_id = l.id AND c.subtipo = 'disponivel')
  ), contra AS (
    -- liquidação de competência: classifica pela categoria do lançamento de origem
    SELECT k.*, p.conta_id, c.subtipo,
           CASE WHEN c.subtipo IN ('valores_receber','contas_pagar') AND k.liquidacao_de IS NOT NULL
                THEN coalesce((SELECT co.categoria_id FROM financas.partidas po JOIN financas.contas co ON co.id = po.conta_id
                                WHERE po.lancamento_id = k.liquidacao_de
                                  AND co.subtipo NOT IN ('valores_receber','contas_pagar','disponivel')
                                ORDER BY po.debito + po.credito DESC LIMIT 1), c.categoria_id)
                ELSE c.categoria_id END AS categoria_id,
           (p.credito - p.debito) AS v
      FROM caixa k
      JOIN financas.partidas p ON p.lancamento_id = k.id
      JOIN financas.contas c ON c.id = p.conta_id
     WHERE c.subtipo <> 'disponivel'
  ), comp AS (
    SELECT fatura_id, categoria_id, lancamento_id, sum(valor) AS valor,
           sum(sum(valor)) OVER (PARTITION BY fatura_id) AS total
      FROM financas.v_fatura_composicao WHERE familia_id = p_familia
     GROUP BY fatura_id, categoria_id, lancamento_id
  )
  -- realizado: contrapartida comum
  SELECT date_trunc('month', k.data_pagamento)::date, 'realizado', k.data_pagamento, k.id, k.fatura_id,
         k.descricao, k.categoria_id, k.v
    FROM contra k
   WHERE NOT (k.subtipo = 'cartao' AND k.fatura_id IS NOT NULL
              AND EXISTS (SELECT 1 FROM comp WHERE comp.fatura_id = k.fatura_id AND comp.total > 0))
  UNION ALL
  -- realizado: pagamento de fatura rateado pela composição
  SELECT date_trunc('month', k.data_pagamento)::date, 'realizado', k.data_pagamento, k.id, k.fatura_id,
         k.descricao, cp.categoria_id, k.v * cp.valor / cp.total
    FROM contra k JOIN comp cp ON cp.fatura_id = k.fatura_id
   WHERE k.subtipo = 'cartao' AND k.fatura_id IS NOT NULL AND cp.total > 0
  UNION ALL
  -- previsto: saldo em aberto de faturas que vencem no período
  SELECT date_trunc('month', f.data_vencimento)::date, 'previsto', f.data_vencimento, cp.lancamento_id, f.id,
         'Fatura ' || ca.nome || ' ' || to_char(f.referencia,'MM/YYYY'), cp.categoria_id,
         -f.saldo_aberto * cp.valor / cp.total
    FROM financas.v_faturas_base f
    JOIN financas.cartoes ca ON ca.id = f.cartao_id
    JOIN comp cp ON cp.fatura_id = f.id
   WHERE f.familia_id = p_familia AND f.saldo_aberto > 0 AND cp.total > 0
     AND f.data_vencimento BETWEEN p_inicio AND p_fim;
$$;

-- Fluxo consolidado: mês × (grupo > subgrupo > categoria) com subtotais
-- (GROUPING SETS). nivel: 0=total do mês/natureza, 1=grupo, 2=subgrupo, 3=categoria
CREATE OR REPLACE FUNCTION financas.fluxo_caixa(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (mes date, natureza text, nivel int, grupo text, subgrupo text, categoria text,
               categoria_id uuid, entradas numeric, saidas numeric, liquido numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH d AS (
    SELECT d.mes, d.natureza, d.valor, k3.id AS cat_id, k3.nome AS cat, k2.nome AS sub, k1.nome AS grp,
           k1.ordem AS o1, k2.ordem AS o2, k3.ordem AS o3
      FROM financas.fluxo_caixa_detalhe(p_familia, p_inicio, p_fim) d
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

-- Saldo de disponível numa data (para saldo inicial/final do fluxo)
CREATE OR REPLACE FUNCTION financas.saldo_disponivel(p_familia uuid, p_data date)
RETURNS numeric LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT coalesce(sum(p.debito - p.credito), 0)
    FROM financas.partidas p
    JOIN financas.lancamentos l ON l.id = p.lancamento_id
    JOIN financas.contas c ON c.id = p.conta_id
   WHERE p.familia_id = p_familia AND c.subtipo = 'disponivel' AND l.data_pagamento <= p_data;
$$;

-- Evolução mensal do patrimônio líquido
CREATE OR REPLACE FUNCTION financas.evolucao_pl(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (mes date, ativo numeric, passivo numeric, pl numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT m::date,
         max(valor) FILTER (WHERE b.codigo = 'T.A'),
         max(valor) FILTER (WHERE b.codigo = 'T.P'),
         max(valor) FILTER (WHERE b.codigo = 'T.PL')
    FROM generate_series(date_trunc('month', p_inicio), p_fim, interval '1 month') m
    CROSS JOIN LATERAL financas.balanco(p_familia, (m + interval '1 month - 1 day')::date) b
   GROUP BY m ORDER BY m;
$$;

GRANT SELECT ON ALL TABLES IN SCHEMA financas TO authenticated;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA financas TO authenticated;
