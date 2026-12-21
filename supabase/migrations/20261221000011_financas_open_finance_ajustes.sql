-- =============================================================================
-- 0011 — Ajustes da carga inicial real (Nubank via Belvo)
--
-- • grupo_externo(): no Nubank as parcelas de uma compra chegam com descrição e
--   cartão virtual diferentes; o que elas têm em comum é transacted_at e o nº de
--   parcelas. A chave passa a ser conta | transacted_at | nº de parcelas.
-- • _stage_belvo(): grava um lote bruto em transacoes_externas sem processar
--   (usado pela tarefa diária: várias páginas da Belvo e depois um único
--   sincronizar_open_finance com '[]'). Só para service role / postgres.
-- • _of_pagamento(): pagamento abate a fatura MAIS ANTIGA com saldo (FIFO), como
--   o banco faz. Antes ia para a fatura fechada mais recente, o que jogava um
--   pagamento antecipado (feito antes do fechamento) na fatura errada.
--
-- DOWN:
--   DROP FUNCTION financas._stage_belvo(uuid,text,jsonb);
--   Reaplicar grupo_externo() e _of_pagamento() de 0010.
-- =============================================================================

CREATE OR REPLACE FUNCTION financas.grupo_externo(e jsonb, p_conta_externa text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT CASE
    WHEN coalesce((e->'credit_card_data'->>'number_of_installments')::int, 1) > 1 THEN
      'p:' || md5(concat_ws('|', p_conta_externa, e->>'transacted_at', e->'credit_card_data'->>'number_of_installments'))
    ELSE 't:' || (e->>'transaction_id')
  END;
$$;

CREATE OR REPLACE FUNCTION financas._stage_belvo(p_familia uuid, p_conta text, p jsonb) RETURNS int
LANGUAGE sql SET search_path = '' AS $$
  WITH ins AS (
  INSERT INTO financas.transacoes_externas (familia_id, fonte, transacao_id, conta_externa_id, data, valor, descricao, grupo, dados)
  SELECT p_familia, 'belvo', e->>'transaction_id', p_conta, (e->>'date')::date,
         CASE WHEN e->>'type' = 'INFLOW' THEN 1 ELSE -1 END * abs((e->>'amount')::numeric),
         coalesce(nullif(trim(e->>'description'), ''), '(sem descrição)'),
         financas.grupo_externo(e, p_conta), e || '{"status":"PROCESSED"}'
    FROM jsonb_array_elements(p) e
   WHERE coalesce(e->>'status', 'PROCESSED') = 'PROCESSED' AND (e->>'amount')::numeric <> 0
  ON CONFLICT DO NOTHING RETURNING 1)
  SELECT count(*)::int FROM ins;
$$;
REVOKE EXECUTE ON FUNCTION financas._stage_belvo(uuid,text,jsonb) FROM PUBLIC, authenticated, anon;

CREATE OR REPLACE FUNCTION financas._of_pagamento(p_cartao uuid, p_conta_pag uuid, p_valor numeric, p_data date, p_fonte text)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_fat uuid; v_l uuid;
BEGIN
  -- a fatura mais antiga com saldo, mesmo ainda aberta (pagamento antecipado)
  SELECT f.id INTO v_fat FROM financas.v_faturas_base f
   WHERE f.cartao_id = p_cartao AND f.total_fatura - f.total_pago > 0
   ORDER BY f.referencia LIMIT 1;
  IF v_fat IS NULL THEN v_fat := financas.fatura_da_compra(p_cartao, p_data, 0); END IF;
  v_l := financas.pagar_fatura(v_fat, p_valor, p_data, p_conta_pag);
  UPDATE financas.lancamentos SET origem_externa = p_fonte WHERE id = v_l;
  RETURN v_l;
END $$;
REVOKE EXECUTE ON FUNCTION financas._of_pagamento(uuid,uuid,numeric,date,text) FROM PUBLIC, authenticated, anon;
