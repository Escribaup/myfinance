-- =============================================================================
-- 0016 — Fluxo de caixa: categorias próprias, entradas/saídas e saldos que fecham
--  1. Contas criadas depois do plano padrão herdavam a categoria da primeira conta do grupo
--     (ex.: "Gastos diversos" aparecia como "Não classificado"). Cada uma ganha a sua.
--  2. Estorno e original do mesmo mês saem do fluxo (líquido não muda).
--  3. fluxo_caixa_resumo: inicial + entradas − saídas = final, mês a mês, inclusive previsão.
-- Não altera lançamentos, partidas nem saldos.
--
-- DOWN (nesta ordem):
--   DROP FUNCTION financas.fluxo_caixa_resumo(uuid,date,date);
--   recriar financas.fluxo_caixa_detalhe com o corpo da migration 0003
--   recriar financas.criar_conta com o corpo da migration 0004
--   DROP FUNCTION financas._categoria_da_conta(uuid,text,text,text);
--   UPDATE financas.contas c SET categoria_id = b.categoria_id
--     FROM financas._bkp_0016_categorias b WHERE b.conta_id = c.id;
--   DELETE FROM financas.categorias k USING financas._bkp_0016_novas n WHERE n.categoria_id = k.id;
--     (categorias de contas criadas depois da 0016 continuam; são inofensivas)
--   DROP TABLE financas._bkp_0016_categorias, financas._bkp_0016_novas;
-- =============================================================================

-- Categoria de caixa própria para uma conta analítica; NULL quando o grupo não tem categoria-pai.
CREATE FUNCTION financas._categoria_da_conta(p_familia uuid, p_pai_codigo text, p_codigo text, p_nome text)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_pai financas.categorias; v_cod text; v_seq int; v_id uuid;
BEGIN
  SELECT * INTO v_pai FROM financas.categorias
   WHERE familia_id = p_familia AND nivel = 2 AND codigo = CASE WHEN p_pai_codigo = '1.2.2' THEN 'P.2.1' ELSE p_pai_codigo END;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT coalesce(max(regexp_replace(codigo, '^.*\.', '')::int), 0) + 1 INTO v_seq
    FROM financas.categorias WHERE pai_id = v_pai.id;
  v_cod := CASE WHEN p_pai_codigo = '1.2.2' THEN 'P.2.1.' || lpad(v_seq::text, 2, '0') ELSE p_codigo END;
  SELECT id INTO v_id FROM financas.categorias WHERE familia_id = p_familia AND codigo = v_cod;
  IF v_id IS NULL THEN
    INSERT INTO financas.categorias (familia_id, pai_id, nivel, codigo, nome, ordem)
    VALUES (p_familia, v_pai.id, 3, v_cod, p_nome, regexp_replace(v_cod, '^.*\.', '')::int) RETURNING id INTO v_id;
  END IF;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION financas.criar_conta(p_familia uuid, p_pai_codigo text, p_nome text,
                                                p_subtipo financas.subtipo_conta DEFAULT NULL, p_categoria uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_pai financas.contas; v_cod text; v_id uuid; v_seq int; v_sub financas.subtipo_conta;
        v_cat uuid := p_categoria;
BEGIN
  SELECT * INTO v_pai FROM financas.contas WHERE familia_id = p_familia AND codigo = p_pai_codigo;
  IF NOT FOUND THEN RAISE EXCEPTION 'Conta-pai % não encontrada', p_pai_codigo; END IF;
  SELECT coalesce(max(nullif(regexp_replace(codigo, '^.*\.', ''), '')::int), 0) + 1 INTO v_seq
    FROM financas.contas WHERE pai_id = v_pai.id;
  v_cod := p_pai_codigo || '.' || lpad(v_seq::text,
             coalesce((SELECT max(length(regexp_replace(codigo, '^.*\.', ''))) FROM financas.contas WHERE pai_id = v_pai.id),
                      CASE WHEN v_pai.nivel = 3 THEN 2 ELSE 1 END), '0');
  v_sub := coalesce(p_subtipo, CASE WHEN v_pai.nivel = 3 THEN
             (SELECT subtipo FROM financas.contas WHERE pai_id = v_pai.id AND analitica LIMIT 1) END,
             CASE WHEN v_pai.nivel < 3 THEN 'sintetica'::financas.subtipo_conta WHEN v_pai.classe IN ('receita','despesa') THEN 'resultado'::financas.subtipo_conta END);
  IF v_sub IS NULL THEN RAISE EXCEPTION 'Informe o subtipo da conta'; END IF;
  -- Conta nova de receita, despesa ou bens ganha categoria de caixa própria (antes herdava a da primeira irmã)
  IF v_cat IS NULL AND v_sub IN ('resultado','bens') THEN
    v_cat := financas._categoria_da_conta(p_familia, p_pai_codigo, v_cod, p_nome);
  END IF;
  INSERT INTO financas.contas (familia_id, pai_id, codigo, nome, classe, nivel, analitica, subtipo,
                               grupo_balanco, natureza, categoria_id)
  VALUES (p_familia, v_pai.id, v_cod, p_nome, v_pai.classe, v_pai.nivel + 1, v_sub <> 'sintetica', v_sub,
          v_pai.grupo_balanco, v_pai.natureza,
          coalesce(v_cat, (SELECT categoria_id FROM financas.contas WHERE pai_id = v_pai.id AND categoria_id IS NOT NULL LIMIT 1)))
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

-- Contas existentes que dividem a categoria de outra conta
CREATE TABLE financas._bkp_0016_categorias (conta_id uuid PRIMARY KEY, categoria_id uuid);
CREATE TABLE financas._bkp_0016_novas (categoria_id uuid PRIMARY KEY);
ALTER TABLE financas._bkp_0016_categorias ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas._bkp_0016_novas ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON financas._bkp_0016_categorias, financas._bkp_0016_novas FROM PUBLIC, anon, authenticated;

DO $$
DECLARE r record; v_cat uuid;
BEGIN
  FOR r IN
    SELECT c.id, c.familia_id, c.codigo, c.nome, c.categoria_id, pai.codigo AS pai_codigo
      FROM financas.contas c
      JOIN financas.contas pai ON pai.id = c.pai_id
      JOIN financas.categorias k ON k.id = c.categoria_id
     WHERE c.analitica
       AND ((c.subtipo = 'resultado' AND k.codigo <> c.codigo)
         OR (c.subtipo = 'bens' AND pai.codigo = '1.2.2' AND right(k.codigo, 2) <> right(c.codigo, 2)))
     ORDER BY c.familia_id, c.codigo
  LOOP
    v_cat := financas._categoria_da_conta(r.familia_id, r.pai_codigo, r.codigo, r.nome);
    CONTINUE WHEN v_cat IS NULL;
    INSERT INTO financas._bkp_0016_categorias VALUES (r.id, r.categoria_id);
    INSERT INTO financas._bkp_0016_novas VALUES (v_cat) ON CONFLICT DO NOTHING;
    UPDATE financas.contas SET categoria_id = v_cat WHERE id = r.id;
  END LOOP;
  -- Transferências entre contas próprias: categoria de transferência, não "Valores a receber"
  FOR r IN SELECT c.id, c.categoria_id, k.id AS nova FROM financas.contas c
             JOIN financas.categorias k ON k.familia_id = c.familia_id AND k.papel = 'transferencia'
            WHERE c.codigo = '1.1.3.03' AND c.nome ILIKE 'Transferências entre contas%' AND c.categoria_id IS DISTINCT FROM k.id
  LOOP
    INSERT INTO financas._bkp_0016_categorias VALUES (r.id, r.categoria_id);
    UPDATE financas.contas SET categoria_id = r.nova WHERE id = r.id;
  END LOOP;
END $$;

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

-- Resumo mensal do fluxo. Entradas e saídas são o que cada lançamento moveu no disponível;
-- transferências entre contas próprias contam só pela sobra do mês. Saldo de abertura entra no
-- saldo inicial do mês. Nos meses com previsão, o saldo final é projetado e passa ao mês seguinte.
CREATE FUNCTION financas.fluxo_caixa_resumo(p_familia uuid, p_inicio date, p_fim date)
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
  ), mov AS (
    SELECT d.mes, d.natureza, sum(d.valor) AS v
      FROM det d, lim WHERE d.mes >= lim.ini
     GROUP BY d.mes, d.natureza, CASE WHEN d.transf THEN 'T' WHEN d.natureza = 'previsto' THEN 'F' || d.fatura_id ELSE 'L' || d.lancamento_id END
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

REVOKE EXECUTE ON FUNCTION financas.fluxo_caixa_resumo(uuid,date,date), financas._categoria_da_conta(uuid,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION financas.fluxo_caixa_resumo(uuid,date,date), financas._categoria_da_conta(uuid,text,text,text) TO authenticated, service_role;
