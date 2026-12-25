-- =============================================================================
-- 0019 — Detalhe do fluxo de caixa mostra a compra, não o nome da fatura
--  Antes: "Pagamento fatura Cartão X 12/2026" repetido em todas as linhas.
--  Agora: "RESTAURANTE Y · 17/11 · Cartão X" e, nas parceladas, "LOJA Z · 21/11 · parcela 2/10 · Cartão X".
-- Só muda o texto da coluna descricao: valores, datas, categorias, lançamentos e saldos ficam iguais.
--
-- DOWN (nesta ordem):
--   recriar financas.fluxo_caixa_detalhe com o corpo da migration 0016
--   DROP FUNCTION financas._descricao_compra(text,financas.tipo_lancamento,date,int,int);
-- =============================================================================

-- Compras trazidas do saldo de abertura não têm a data original (fica só o nome) e guardam no texto
-- a numeração real das parcelas: "(parcelas 6–8/8)" com número interno 1 é a parcela 6/8.
CREATE FUNCTION financas._descricao_compra(p_descricao text, p_tipo financas.tipo_lancamento, p_data date, p_numero int, p_total int)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT regexp_replace(regexp_replace(regexp_replace(p_descricao, '^Saldo de abertura — ', ''),
                        ' \((\d+x|parcelas \d+–\d+/\d+)\)$', ''), '\s+', ' ', 'g')
      || CASE WHEN p_tipo = 'abertura' OR p_descricao LIKE 'Saldo de abertura — %' THEN '' ELSE ' · ' || to_char(p_data, 'DD/MM') END
      || CASE WHEN m IS NOT NULL THEN ' · parcela ' || (m[1]::int + coalesce(p_numero, 1) - 1) || '/' || m[2]
              WHEN p_total > 1 THEN ' · parcela ' || p_numero || '/' || p_total ELSE '' END
    FROM (SELECT regexp_match(p_descricao, '\(parcelas (\d+)–\d+/(\d+)\)$') AS m) x;
$$;

CREATE OR REPLACE FUNCTION financas.fluxo_caixa_detalhe(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (mes date, natureza text, data date, lancamento_id uuid, fatura_id uuid, descricao text,
               categoria_id uuid, valor numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH caixa AS (   -- lançamentos que movimentam disponível no período
    SELECT l.id, l.data_pagamento, l.descricao, l.fatura_id, l.tipo, l.liquidacao_de
      FROM financas.lancamentos l
     WHERE l.familia_id = p_familia AND l.tipo <> 'abertura'
       -- estorno e original do mesmo mês se anulam: ficam fora para não inflar entradas e saídas
       AND NOT EXISTS (SELECT 1 FROM financas.lancamentos o
                        WHERE (o.id = l.estorno_de OR o.estorno_de = l.id)
                          AND date_trunc('month', o.data_pagamento) = date_trunc('month', l.data_pagamento))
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
  ), compra AS (   -- o que aparece na tela: a compra, não o pagamento da fatura
    SELECT cp.*, coalesce(financas._descricao_compra(l.descricao, l.tipo, l.data_competencia, pa.numero, pa.total_parcelas),
                          'Saldo anterior da fatura') || ' · ' || ca.nome AS descricao
      FROM comp cp
      JOIN financas.faturas f ON f.id = cp.fatura_id
      JOIN financas.cartoes ca ON ca.id = f.cartao_id
      LEFT JOIN financas.lancamentos l ON l.id = cp.lancamento_id
      LEFT JOIN (SELECT p.lancamento_id, p.fatura_id, min(p.numero) AS numero, max(p.total_parcelas) AS total_parcelas
                   FROM financas.parcelas p WHERE p.familia_id = p_familia GROUP BY 1, 2) pa
             ON pa.lancamento_id = cp.lancamento_id AND pa.fatura_id = cp.fatura_id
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
         cp.descricao, cp.categoria_id, k.v * cp.valor / cp.total
    FROM contra k JOIN compra cp ON cp.fatura_id = k.fatura_id
   WHERE k.subtipo = 'cartao' AND k.fatura_id IS NOT NULL AND cp.total > 0
  UNION ALL
  -- previsto: saldo em aberto de faturas que vencem no período
  SELECT date_trunc('month', f.data_vencimento)::date, 'previsto', f.data_vencimento, cp.lancamento_id, f.id,
         cp.descricao, cp.categoria_id,
         -f.saldo_aberto * cp.valor / cp.total
    FROM financas.v_faturas_base f
    JOIN compra cp ON cp.fatura_id = f.id
   WHERE f.familia_id = p_familia AND f.saldo_aberto > 0 AND cp.total > 0
     AND f.data_vencimento BETWEEN p_inicio AND p_fim;
$$;

REVOKE EXECUTE ON FUNCTION financas._descricao_compra(text,financas.tipo_lancamento,date,int,int) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION financas._descricao_compra(text,financas.tipo_lancamento,date,int,int) TO authenticated, service_role;
