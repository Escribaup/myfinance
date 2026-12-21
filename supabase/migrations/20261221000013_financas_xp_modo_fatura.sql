-- =============================================================================
-- 0013 — Cartão e conta XP (modo de fatura por vencimento/lançamento)
--
-- A XP difere de Nubank/Itaú em três pontos:
--   1. bill_forecast_date não indica a fatura (ex.: parcela 3/3 da fatura jan/27 vem
--      com previsão "2026-12"); a fatura certa é bill_due_date, quando presente, ou
--      a data de lançamento (accounting_date) pelo fechamento do cartão;
--   2. as parcelas de uma compra repetem `date` e valor, mas NÃO repetem
--      transacted_at nem a descrição — o agrupamento atual separaria as parcelas;
--   3. o pagamento vem como "Pgto fatura" no cartão e "PAGAMENTO DE FATURA"
--      (Bills & Utilities / BOLETO) na conta.
--
-- • contas_externas.modo_fatura: 'previsao' (padrão; Nubank, Itaú — inalterado) ou
--   'vencimento' (XP).
-- • _of_ref_fatura(cartão, dados, data, modo): mês de referência da fatura.
-- • grupo_externo(e, conta, modo): no modo 'vencimento' agrupa parcelas por
--   conta + date + nº de parcelas + valor. A versão de 2 argumentos continua igual.
-- • _stage_belvo, _of_compra e sincronizar_open_finance passam o modo adiante.
-- • _of_pag_cartao aceita "Pgto/Pagto/Pagamento (de) fatura"; _of_pag_conta aceita
--   descrição "PAGAMENTO DE FATURA".
--
-- DOWN:
--   Reaplicar _of_pag_cartao, _of_pag_conta e sincronizar_open_finance de 0012,
--   _stage_belvo de 0011 e _of_compra de 0010; depois
--   DROP FUNCTION financas._of_ref_fatura(uuid,jsonb,date,text),
--                 financas.grupo_externo(jsonb,text,text);
--   ALTER TABLE financas.contas_externas DROP COLUMN modo_fatura;
-- =============================================================================

ALTER TABLE financas.contas_externas
  ADD COLUMN modo_fatura text NOT NULL DEFAULT 'previsao' CHECK (modo_fatura IN ('previsao','vencimento'));

CREATE OR REPLACE FUNCTION financas._of_ref_fatura(p_cartao uuid, d jsonb, p_data date, p_modo text)
RETURNS date LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_due date := (d->'credit_card_data'->>'bill_due_date')::date; v_fat uuid; v_ref date;
BEGIN
  IF coalesce(p_modo, 'previsao') = 'vencimento' THEN
    IF v_due IS NOT NULL THEN RETURN date_trunc('month', v_due)::date; END IF;
    -- dois comandos: a fatura criada por fatura_da_compra só fica visível no comando seguinte
    v_fat := financas.fatura_da_compra(p_cartao, coalesce((d->>'accounting_date')::date, p_data), 0);
    SELECT f.referencia INTO v_ref FROM financas.faturas f WHERE f.id = v_fat;
    RETURN v_ref;
  END IF;
  RETURN coalesce(to_date(d->'credit_card_data'->>'bill_forecast_date', 'YYYY-MM'), date_trunc('month', v_due)::date);
END $$;

CREATE OR REPLACE FUNCTION financas.grupo_externo(e jsonb, p_conta_externa text, p_modo text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT CASE
    WHEN coalesce(p_modo, 'previsao') = 'vencimento'
     AND coalesce((e->'credit_card_data'->>'number_of_installments')::int, 1) > 1 THEN
      'p:' || md5(concat_ws('|', p_conta_externa, e->>'date', e->'credit_card_data'->>'number_of_installments',
                            abs((e->>'amount')::numeric)::text))
    ELSE financas.grupo_externo(e, p_conta_externa)
  END;
$$;

CREATE OR REPLACE FUNCTION financas._of_pag_cartao(d jsonb) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT coalesce(d->>'type', 'INFLOW') = 'INFLOW' AND (
         d->>'operation_type' = 'PAGAMENTO_FATURA'
      OR upper(coalesce(d->>'operation_type_additional_info', '')) LIKE 'PAGAMENTO%'
      OR upper(coalesce(d->>'description', '')) LIKE 'PAGAMENTO%'
      OR coalesce(d->>'description', '') ~* '^\s*(pgto|pagto)\.?\s+(de\s+)?fatura');
$$;

CREATE OR REPLACE FUNCTION financas._of_pag_conta(d jsonb) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT coalesce(d->>'type', 'OUTFLOW') = 'OUTFLOW' AND (
         d->>'operation_type_additional_info' = 'PAGAMENTO_FATURA'
      OR (d->>'category' = 'Credits & Loans' AND d->>'subcategory' = 'Credit Card')
      OR upper(coalesce(d->>'description', '')) LIKE 'PAGAMENTO DE FATURA%');
$$;

CREATE OR REPLACE FUNCTION financas._stage_belvo(p_familia uuid, p_conta text, p jsonb) RETURNS int
LANGUAGE sql SET search_path = '' AS $$
  WITH ins AS (
  INSERT INTO financas.transacoes_externas (familia_id, fonte, transacao_id, conta_externa_id, data, valor, descricao, grupo, dados)
  SELECT p_familia, 'belvo', e->>'transaction_id', p_conta, (e->>'date')::date,
         CASE WHEN e->>'type' = 'INFLOW' THEN 1 ELSE -1 END * abs((e->>'amount')::numeric),
         coalesce(nullif(trim(e->>'description'), ''), '(sem descrição)'),
         financas.grupo_externo(e, p_conta, coalesce((SELECT x.modo_fatura FROM financas.contas_externas x
                                     WHERE x.familia_id = p_familia AND x.fonte = 'belvo' AND x.conta_externa_id = p_conta), 'previsao')), e || '{"status":"PROCESSED"}'
    FROM jsonb_array_elements(p) e
   WHERE coalesce(e->>'status', 'PROCESSED') = 'PROCESSED' AND (e->>'amount')::numeric <> 0
  ON CONFLICT DO NOTHING RETURNING 1)
  SELECT count(*)::int FROM ins;
$$;

CREATE OR REPLACE FUNCTION financas._of_compra(p_familia uuid, p_fonte text, p_cartao uuid, p_grupo text, p_inicio date)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE c financas.cartoes; r0 financas.transacoes_externas; v_l uuid; v_n int; v_abertura boolean;
        v_mes_ini date := date_trunc('month', p_inicio)::date; v_total numeric; v_cat record; v_conta_deb uuid;
        v_rev boolean; v_desc text; v_data date; v_fat uuid; v_venc1 date; v_k int := 0; v_qtd int; p record;
        v_ref date; v_tent int; v_modo text;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);
  SELECT * INTO c FROM financas.cartoes WHERE id = p_cartao;

  -- já lançada (parcelas que chegaram depois): só vincula
  SELECT id INTO v_l FROM financas.lancamentos WHERE familia_id = p_familia AND id_externo = 'g:' || p_grupo;
  IF v_l IS NOT NULL THEN
    UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
     WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = p_grupo AND status IN ('pendente','erro');
    RETURN v_l;
  END IF;

  SELECT * INTO r0 FROM financas.transacoes_externas
   WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = p_grupo
   ORDER BY coalesce((dados->'credit_card_data'->>'installment_identifier')::int, 1) LIMIT 1;
  SELECT x.modo_fatura INTO v_modo FROM financas.contas_externas x
   WHERE x.familia_id = p_familia AND x.fonte = p_fonte AND x.conta_externa_id = r0.conta_externa_id;
  v_n := greatest(coalesce((r0.dados->'credit_card_data'->>'number_of_installments')::int, 1), 1);
  v_desc := trim(regexp_replace(r0.descricao, '\s*\d{1,2}/\d{1,2}\s*$', ''));
  SELECT min(data) INTO v_data FROM financas.transacoes_externas
   WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = p_grupo;

  -- parcelas conhecidas + extrapolação das que faltarem
  IF to_regclass('pg_temp._of_parc') IS NULL THEN
    CREATE TEMP TABLE _of_parc (numero int, valor numeric(14,2), ref date, fatura uuid) ON COMMIT DROP;
  END IF;
  TRUNCATE _of_parc;
  INSERT INTO _of_parc
  SELECT DISTINCT ON (k) k, -t.valor,
         coalesce(financas._of_ref_fatura(p_cartao, t.dados, t.data, v_modo),
                  (SELECT referencia FROM financas.faturas WHERE id = financas.fatura_da_compra(p_cartao, t.data, 0))),
         NULL::uuid
    FROM financas.transacoes_externas t
    CROSS JOIN LATERAL (SELECT coalesce((t.dados->'credit_card_data'->>'installment_identifier')::int, 1) AS k) kk
   WHERE t.familia_id = p_familia AND t.fonte = p_fonte AND t.grupo = p_grupo AND t.valor < 0
   ORDER BY k;
  INSERT INTO _of_parc
  SELECT g, x.valor, (x.ref + make_interval(months => g - x.numero))::date, NULL::uuid
    FROM generate_series(1, v_n) g
    CROSS JOIN LATERAL (SELECT * FROM _of_parc o ORDER BY abs(o.numero - g) LIMIT 1) x
   WHERE NOT EXISTS (SELECT 1 FROM _of_parc o WHERE o.numero = g);

  v_abertura := v_data < p_inicio;
  IF v_abertura THEN
    DELETE FROM _of_parc WHERE ref < v_mes_ini;
    IF NOT EXISTS (SELECT 1 FROM _of_parc) THEN
      UPDATE financas.transacoes_externas SET status = 'anterior', erro = NULL, processada_em = now()
       WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = p_grupo AND status IN ('pendente','erro');
      RETURN NULL;
    END IF;
    v_conta_deb := financas.conta_codigo(p_familia, '3.1.1.01'); v_rev := true;
  ELSE
    SELECT * INTO v_cat FROM financas._of_categorizar(p_familia, v_desc, -(SELECT sum(valor) FROM _of_parc), c.conta_id,
                                                      r0.dados->>'category', r0.dados->>'subcategory', true);
    v_conta_deb := v_cat.conta_id; v_rev := v_cat.revisado;
  END IF;
  SELECT sum(valor), count(*) INTO v_total, v_qtd FROM _of_parc;

  -- resolve as faturas antes do lançamento (data_pagamento é imutável depois)
  FOR p IN SELECT * FROM _of_parc ORDER BY numero LOOP
    v_ref := p.ref; v_tent := 0;
    LOOP   -- fatura já paga não aceita parcela nova: vai para a próxima em aberto
      v_fat := financas.fatura_por_referencia(p_cartao, v_ref);
      EXIT WHEN NOT EXISTS (SELECT 1 FROM financas.v_faturas_base f WHERE f.id = v_fat AND f.total_pago > 0) OR v_tent > 24;
      v_ref := (v_ref + interval '1 month')::date; v_tent := v_tent + 1;
    END LOOP;
    UPDATE _of_parc SET fatura = v_fat WHERE numero = p.numero;
  END LOOP;
  SELECT f.data_vencimento INTO v_venc1 FROM _of_parc o JOIN financas.faturas f ON f.id = o.fatura
   ORDER BY o.numero LIMIT 1;

  INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao, observacao,
                                    id_externo, conta_origem_id, revisado, origem_externa)
  VALUES (p_familia, CASE WHEN v_abertura THEN 'abertura' ELSE 'compra_cartao' END::financas.tipo_lancamento,
          CASE WHEN v_abertura THEN p_inicio ELSE v_data END, v_venc1,
          CASE WHEN v_abertura THEN 'Saldo de abertura — ' || v_desc ||
                    CASE WHEN v_n > 1 THEN format(' (parcelas %s–%s/%s)', (SELECT min(numero) FROM _of_parc), (SELECT max(numero) FROM _of_parc), v_n) ELSE '' END
               ELSE v_desc || CASE WHEN v_n > 1 THEN ' (' || v_n || 'x)' ELSE '' END END,
          CASE WHEN v_abertura THEN 'Compra de ' || to_char(v_data, 'DD/MM/YYYY') || ' anterior à data de início' END,
          'g:' || p_grupo, c.conta_id, v_rev, p_fonte)
  RETURNING id INTO v_l;
  INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
  VALUES (v_l, p_familia, v_conta_deb, v_total, 0), (v_l, p_familia, c.conta_id, 0, v_total);

  FOR p IN SELECT * FROM _of_parc ORDER BY numero LOOP
    v_k := v_k + 1;
    INSERT INTO financas.parcelas (familia_id, lancamento_id, cartao_id, numero, total_parcelas, valor, fatura_id)
    VALUES (p_familia, v_l, p_cartao,
            CASE WHEN v_abertura THEN v_k ELSE p.numero END,
            CASE WHEN v_abertura THEN v_qtd ELSE v_n END, p.valor, p.fatura);
  END LOOP;

  UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
   WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = p_grupo AND status IN ('pendente','erro');
  RETURN v_l;
END $$;

CREATE OR REPLACE FUNCTION financas.sincronizar_open_finance(
  p_familia uuid, p_fonte text, p_conta_externa text, p_saldo numeric, p_transacoes jsonb,
  p_saldo_em date DEFAULT financas.hoje())
RETURNS jsonb LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE cfg financas.config_familia; ce financas.contas_externas; v_conta financas.contas; v_cartao financas.cartoes;
        v_ini date; v_recebidas int := 0; v_erros int := 0; v_mov numeric; v_sab numeric; v_l uuid; g record; t record;
        v_cat_conta uuid; v_cat_rev boolean; v_pl uuid; v_eh_pag boolean; v_doc text; v_transf uuid; v_saldo_app numeric; v_par record;
        v_fat uuid; v_ref date; v_desc text;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);
  SELECT * INTO cfg FROM financas.config_familia WHERE familia_id = p_familia;
  IF cfg.data_inicio IS NULL THEN RAISE EXCEPTION 'Defina a data de início com financas.configurar_familia()'; END IF;
  v_ini := cfg.data_inicio;
  SELECT * INTO ce FROM financas.contas_externas
   WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa;
  IF NOT FOUND THEN RAISE EXCEPTION 'Conta externa % não vinculada (financas.vincular_conta_externa)', p_conta_externa; END IF;
  SELECT * INTO v_conta FROM financas.contas WHERE id = ce.conta_id;
  SELECT * INTO v_cartao FROM financas.cartoes WHERE id = ce.cartao_id;
  v_pl := financas.conta_codigo(p_familia, '3.1.1.01');
  PERFORM financas.semear_mapa_categorias(p_familia, p_fonte);

  -- 1) guarda as transações brutas (só PROCESSED; pendentes mudam de id/valor)
  INSERT INTO financas.transacoes_externas (familia_id, fonte, transacao_id, conta_externa_id, data, valor, descricao, grupo, dados)
  SELECT p_familia, p_fonte, e->>'transaction_id', p_conta_externa, (e->>'date')::date,
         CASE WHEN e->>'type' = 'INFLOW' THEN 1 ELSE -1 END * abs((e->>'amount')::numeric),
         coalesce(nullif(trim(e->>'description'), ''), '(sem descrição)'),
         financas.grupo_externo(e, p_conta_externa, ce.modo_fatura), e
    FROM jsonb_array_elements(coalesce(p_transacoes, '[]')) e
   WHERE coalesce(e->>'status', 'PROCESSED') = 'PROCESSED' AND (e->>'amount')::numeric <> 0
  ON CONFLICT (familia_id, fonte, transacao_id) DO UPDATE
     SET dados = EXCLUDED.dados, data = EXCLUDED.data, valor = EXCLUDED.valor,
         descricao = EXCLUDED.descricao, grupo = EXCLUDED.grupo
   WHERE financas.transacoes_externas.status IN ('pendente','erro');
  GET DIAGNOSTICS v_recebidas = ROW_COUNT;

  -- 2) saldo de abertura da conta (uma vez): saldo informado − movimentos desde o início
  IF v_cartao.id IS NULL AND NOT ce.abertura_feita AND p_saldo IS NOT NULL THEN
    SELECT coalesce(sum(valor), 0) INTO v_mov FROM financas.transacoes_externas
     WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa
       AND data >= v_ini AND data <= p_saldo_em;
    v_sab := p_saldo - v_mov;
    IF v_sab <> 0 THEN
      INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao, observacao,
                                        conta_origem_id, origem_externa)
      VALUES (p_familia, 'abertura', v_ini, v_ini, 'Saldo de abertura — ' || v_conta.nome,
              format('Saldo informado em %s (R$ %s) menos movimentos desde %s', to_char(p_saldo_em,'DD/MM/YYYY'),
                     p_saldo, to_char(v_ini,'DD/MM/YYYY')), v_conta.id, p_fonte)
      RETURNING id INTO v_l;
      INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
      VALUES (v_l, p_familia, v_conta.id, greatest(v_sab,0), greatest(-v_sab,0)),
             (v_l, p_familia, v_pl, greatest(-v_sab,0), greatest(v_sab,0));
    END IF;
    UPDATE financas.contas_externas SET abertura_feita = true, abertura_lancamento_id = v_l WHERE id = ce.id;
  END IF;

  SET CONSTRAINTS ALL DEFERRED;

  IF v_cartao.id IS NOT NULL THEN
    -- 3a) cartão: compras (agrupando parcelas), depois créditos, depois pagamentos
    FOR g IN SELECT grupo, min(data) AS d FROM financas.transacoes_externas
              WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa
                AND status IN ('pendente','erro') AND valor < 0
              GROUP BY grupo ORDER BY 2, 1 LOOP
      BEGIN
        PERFORM financas._of_compra(p_familia, p_fonte, v_cartao.id, g.grupo, v_ini);
        SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
      EXCEPTION WHEN others THEN
        v_erros := v_erros + 1;
        UPDATE financas.transacoes_externas SET status = 'erro', erro = SQLERRM, processada_em = now()
         WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = g.grupo AND status IN ('pendente','erro');
      END;
    END LOOP;

    FOR t IN SELECT * FROM financas.transacoes_externas
              WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa
                AND status IN ('pendente','erro') AND valor > 0
              ORDER BY financas._of_pag_cartao(dados), data, transacao_id LOOP
      BEGIN
        v_eh_pag := financas._of_pag_cartao(t.dados);
        v_ref := financas._of_ref_fatura(v_cartao.id, t.dados, t.data, ce.modo_fatura);
        IF t.data < v_ini AND (v_eh_pag OR v_ref IS NULL OR v_ref < date_trunc('month', v_ini)) THEN
          UPDATE financas.transacoes_externas SET status = 'anterior', processada_em = now()
           WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
          CONTINUE;
        END IF;
        IF v_eh_pag THEN
          -- já existe o mesmo pagamento criado a partir da conta? vincula
          SELECT l.id INTO v_l FROM financas.lancamentos l
            JOIN financas.faturas f ON f.id = l.fatura_id
            JOIN financas.partidas pp ON pp.lancamento_id = l.id AND pp.conta_id = v_cartao.conta_id
           WHERE l.familia_id = p_familia AND l.tipo = 'pagamento_fatura' AND f.cartao_id = v_cartao.id
             AND NOT l.estornado AND pp.debito = t.valor AND abs(l.data_competencia - t.data) <= 3
             AND NOT EXISTS (SELECT 1 FROM financas.transacoes_externas x
                              WHERE x.lancamento_id = l.id AND x.conta_externa_id = p_conta_externa)
           LIMIT 1;
          IF v_l IS NULL THEN
            IF v_cartao.conta_pagamento_id IS NULL THEN
              RAISE EXCEPTION 'Cartão % sem conta de pagamento padrão', v_cartao.nome;
            END IF;
            v_l := financas._of_pagamento(v_cartao.id, v_cartao.conta_pagamento_id, t.valor, t.data, p_fonte);
          END IF;
          UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
           WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
          -- o débito correspondente na conta de pagamento vira espelho
          UPDATE financas.transacoes_externas x SET status = 'espelho', lancamento_id = v_l, erro = NULL, processada_em = now()
            FROM financas.contas_externas cx
           WHERE x.familia_id = p_familia AND cx.familia_id = p_familia AND cx.fonte = x.fonte
             AND cx.conta_externa_id = x.conta_externa_id AND cx.conta_id = v_cartao.conta_pagamento_id
             AND x.status IN ('pendente','erro') AND x.valor = -t.valor AND abs(x.data - t.data) <= 3
             AND financas._of_pag_conta(x.dados);
        ELSE
          -- crédito/estorno na fatura
          v_desc := trim(regexp_replace(t.descricao, '\s*\d{1,2}/\d{1,2}\s*$', ''));
          v_fat := financas.fatura_por_referencia(v_cartao.id, coalesce(v_ref, (SELECT referencia FROM financas.faturas
                                                     WHERE id = financas.fatura_da_compra(v_cartao.id, t.data, 0))));
          IF t.data < v_ini THEN
            v_cat_conta := v_pl; v_cat_rev := true;
          ELSE
            SELECT c.conta_id, c.revisado INTO v_cat_conta, v_cat_rev FROM financas._of_categorizar(p_familia, v_desc, t.valor, v_cartao.conta_id,
                                                              t.dados->>'category', t.dados->>'subcategory', true) c;
          END IF;
          INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao, fatura_id,
                                            id_externo, conta_origem_id, revisado, origem_externa)
          VALUES (p_familia, CASE WHEN t.data < v_ini THEN 'abertura' ELSE 'encargo_cartao' END::financas.tipo_lancamento,
                  greatest(t.data, v_ini), (SELECT data_vencimento FROM financas.faturas WHERE id = v_fat),
                  v_desc || ' (crédito na fatura)', v_fat, 'b:' || t.transacao_id, v_cartao.conta_id,
                  v_cat_rev, p_fonte)
          RETURNING id INTO v_l;
          INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
          VALUES (v_l, p_familia, v_cartao.conta_id, t.valor, 0), (v_l, p_familia, v_cat_conta, 0, t.valor);
          UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
           WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
        END IF;
        SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
      EXCEPTION WHEN others THEN
        v_erros := v_erros + 1;
        UPDATE financas.transacoes_externas SET status = 'erro', erro = SQLERRM, processada_em = now()
         WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
      END;
    END LOOP;

  ELSE
    -- 3b) conta (disponível)
    FOR t IN SELECT * FROM financas.transacoes_externas
              WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa
                AND status IN ('pendente','erro')
              ORDER BY data, transacao_id LOOP
      BEGIN
        IF t.data < v_ini THEN
          UPDATE financas.transacoes_externas SET status = 'anterior', processada_em = now()
           WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
          CONTINUE;
        END IF;
        v_l := NULL;
        -- pagamento de fatura: o lado do cartão manda; aqui só espelha (ou cria após 7 dias sem par)
        IF financas._of_pag_conta(t.dados) AND t.valor < 0 THEN
          SELECT x.lancamento_id INTO v_l FROM financas.transacoes_externas x
           WHERE x.familia_id = p_familia AND x.status = 'lancada' AND x.valor = -t.valor
             AND abs(x.data - t.data) <= 3 AND financas._of_pag_cartao(x.dados)
             AND NOT EXISTS (SELECT 1 FROM financas.transacoes_externas y
                              WHERE y.lancamento_id = x.lancamento_id AND y.status = 'espelho')
           LIMIT 1;
          IF v_l IS NOT NULL THEN
            UPDATE financas.transacoes_externas SET status = 'espelho', lancamento_id = v_l, erro = NULL, processada_em = now()
             WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
            CONTINUE;
          END IF;
          IF t.data > p_saldo_em - 7 THEN CONTINUE; END IF;   -- aguarda o lado do cartão
          SELECT * INTO v_cartao FROM financas.cartoes c WHERE c.conta_pagamento_id = v_conta.id AND c.familia_id = p_familia AND c.ativo
           ORDER BY EXISTS (SELECT 1 FROM financas.v_faturas_base f WHERE f.cartao_id = c.id
                             AND f.total_fatura - f.total_pago = -t.valor) DESC, c.created_at LIMIT 1;
          IF v_cartao.id IS NOT NULL THEN
            v_l := financas._of_pagamento(v_cartao.id, v_conta.id, -t.valor, t.data, p_fonte);
            v_cartao := NULL;
            UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
             WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
            SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
            CONTINUE;
          END IF;
        END IF;

        v_doc := regexp_replace(coalesce(t.dados->'counterparty'->>'document_number', ''), '\D', '', 'g');
        IF v_doc <> '' AND v_doc = ANY(cfg.documentos_proprios) THEN
          v_transf := financas.conta_codigo(p_familia, '1.1.3.03');
          IF v_transf IS NULL THEN
            v_transf := financas.criar_conta(p_familia, '1.1.3', 'Transferências entre contas próprias', 'valores_receber');
          END IF;
          v_cat_conta := v_transf; v_cat_rev := true;
        ELSE
          SELECT c.conta_id, c.revisado INTO v_cat_conta, v_cat_rev FROM financas._of_categorizar(p_familia, t.descricao, t.valor, v_conta.id,
                                                            t.dados->>'category', t.dados->>'subcategory', false) c;
        END IF;
        v_l := financas.registrar(jsonb_build_object(
          'familia_id', p_familia, 'data_competencia', t.data, 'descricao', t.descricao,
          'id_externo', 'b:' || t.transacao_id, 'conta_origem_id', v_conta.id,
          'partidas', CASE WHEN t.valor > 0
            THEN jsonb_build_array(jsonb_build_object('conta_id', v_conta.id, 'debito', t.valor),
                                   jsonb_build_object('conta_id', v_cat_conta, 'credito', t.valor))
            ELSE jsonb_build_array(jsonb_build_object('conta_id', v_cat_conta, 'debito', -t.valor),
                                   jsonb_build_object('conta_id', v_conta.id, 'credito', -t.valor)) END));
        UPDATE financas.lancamentos SET revisado = v_cat_rev, origem_externa = p_fonte WHERE id = v_l;
        UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
         WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
        SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
      EXCEPTION WHEN others THEN
        v_erros := v_erros + 1;
        UPDATE financas.transacoes_externas SET status = 'erro', erro = SQLERRM, processada_em = now()
         WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
      END;
    END LOOP;
  END IF;

  -- 4) conciliação
  SELECT s.saldo INTO v_saldo_app FROM financas.saldos(p_familia, p_saldo_em) s WHERE s.conta_id = v_conta.id;
  UPDATE financas.contas_externas SET ultimo_saldo = p_saldo, ultima_sync = now() WHERE id = ce.id;

  RETURN jsonb_build_object(
    'conta', v_conta.nome,
    'recebidas', v_recebidas,
    'por_status', (SELECT jsonb_object_agg(status, n) FROM (
                     SELECT status, count(*) n FROM financas.transacoes_externas
                      WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa
                      GROUP BY status) z),
    'erros_nesta_execucao', v_erros,
    'saldo_app', coalesce(v_saldo_app, 0),
    'saldo_provedor', p_saldo,
    'diferenca', coalesce(v_saldo_app, 0) - p_saldo);
END $$;

REVOKE EXECUTE ON FUNCTION financas._of_ref_fatura(uuid,jsonb,date,text),
                           financas.grupo_externo(jsonb,text,text),
                           financas._of_pag_cartao(jsonb), financas._of_pag_conta(jsonb),
                           financas._stage_belvo(uuid,text,jsonb),
                           financas._of_compra(uuid,text,uuid,text,date),
                           financas.sincronizar_open_finance(uuid,text,text,numeric,jsonb,date)
  FROM PUBLIC, authenticated, anon;
GRANT EXECUTE ON FUNCTION financas.sincronizar_open_finance(uuid,text,text,numeric,jsonb,date) TO service_role;
