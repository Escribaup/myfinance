-- =============================================================================
-- 0014 — XP: reagrupamento tolerante de parcelas (modo_fatura = 'vencimento')
-- Nos dados reais da XP a mesma compra parcelada chega com:
--   • 1ª parcela com centavos a mais (ex.: 337,17 e depois 337,10 nas demais);
--   • 1ª parcela com `date` 1 dia depois (data UTC da autorização);
--   • descrição das parcelas seguintes com nome do lojista + cidade + "BR".
-- A chave de 0013 (data + valor exatos) separaria essas parcelas em grupos
-- distintos, e cada grupo seria extrapolado para n parcelas (contagem dobrada).
-- _of_reagrupar(família, fonte, conta) roda no sincronizar_open_finance, logo
-- depois de guardar as transações, só para cartões em modo 'vencimento':
--   para cada parcela pendente (n > 1), em ordem de parcela/data, procura o grupo
--   de outra transação com o mesmo nº de parcelas, mesmos 22 primeiros caracteres
--   da descrição, valor com diferença < R$ 1 e data a ±1 dia, que ainda não tenha
--   aquele número de parcela; prefere grupo já lançado, depois o maior.
--   Se o próprio grupo tiver a mesma parcela vinda de outra transação (duas compras
--   iguais no mesmo dia), a parcela vai para um grupo novo.
-- Parcelas que chegam em syncs futuras entram no grupo já lançado (_of_compra só vincula).
--
-- DOWN (reverter):
--   reaplicar a definição de financas.sincronizar_open_finance de 0013;
--   DROP FUNCTION financas._of_reagrupar(uuid,text,text);
-- =============================================================================

CREATE OR REPLACE FUNCTION financas._of_reagrupar(p_familia uuid, p_fonte text, p_conta text)
RETURNS int LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE p record; v_g text; v_mov int := 0;
BEGIN
  FOR p IN SELECT t.transacao_id, t.data, t.valor, t.descricao,
                  (t.dados->'credit_card_data'->>'installment_identifier')::int AS k,
                  (t.dados->'credit_card_data'->>'number_of_installments')::int AS n
             FROM financas.transacoes_externas t
            WHERE t.familia_id = p_familia AND t.fonte = p_fonte AND t.conta_externa_id = p_conta
              AND t.status IN ('pendente','erro') AND t.valor < 0
              AND coalesce((t.dados->'credit_card_data'->>'number_of_installments')::int, 1) > 1
              AND (t.dados->'credit_card_data'->>'installment_identifier') IS NOT NULL
            ORDER BY 5, t.data, t.transacao_id LOOP
    v_g := NULL;
    SELECT a.grupo INTO v_g
      FROM financas.transacoes_externas a
     WHERE a.familia_id = p_familia AND a.fonte = p_fonte AND a.conta_externa_id = p_conta
       AND a.transacao_id <> p.transacao_id AND a.valor < 0
       AND (a.dados->'credit_card_data'->>'number_of_installments')::int = p.n
       AND upper(rtrim(left(a.descricao, 22))) = upper(rtrim(left(p.descricao, 22)))
       AND abs(a.valor - p.valor) < 1 AND abs(a.data - p.data) <= 1
       AND NOT EXISTS (SELECT 1 FROM financas.transacoes_externas b
                        WHERE b.familia_id = p_familia AND b.fonte = p_fonte AND b.grupo = a.grupo
                          AND b.transacao_id <> p.transacao_id
                          AND (b.dados->'credit_card_data'->>'installment_identifier')::int = p.k)
     GROUP BY a.grupo
     ORDER BY bool_or(a.status = 'lancada') DESC, count(*) DESC, a.grupo
     LIMIT 1;
    IF v_g IS NULL THEN
      -- sem grupo compatível: se o próprio grupo já tem esta parcela de outra transação, separa
      SELECT 'p:' || md5(t.grupo || '|' || t.transacao_id) INTO v_g
        FROM financas.transacoes_externas t
       WHERE t.familia_id = p_familia AND t.fonte = p_fonte AND t.transacao_id = p.transacao_id
         AND EXISTS (SELECT 1 FROM financas.transacoes_externas b
                      WHERE b.familia_id = p_familia AND b.fonte = p_fonte AND b.grupo = t.grupo
                        AND b.transacao_id <> t.transacao_id
                        AND (b.dados->'credit_card_data'->>'installment_identifier')::int = p.k);
    END IF;
    IF v_g IS NOT NULL THEN
      UPDATE financas.transacoes_externas SET grupo = v_g
       WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = p.transacao_id AND grupo <> v_g;
      IF FOUND THEN v_mov := v_mov + 1; END IF;
    END IF;
  END LOOP;
  RETURN v_mov;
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

  -- 1b) modo 'vencimento' (XP): junta parcelas com centavos/data/descrição divergentes
  IF v_cartao.id IS NOT NULL AND ce.modo_fatura = 'vencimento' THEN
    PERFORM financas._of_reagrupar(p_familia, p_fonte, p_conta_externa);
  END IF;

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

REVOKE EXECUTE ON FUNCTION financas._of_reagrupar(uuid,text,text),
                           financas.sincronizar_open_finance(uuid,text,text,numeric,jsonb,date)
  FROM PUBLIC, authenticated, anon;
GRANT EXECUTE ON FUNCTION financas.sincronizar_open_finance(uuid,text,text,numeric,jsonb,date) TO service_role;
