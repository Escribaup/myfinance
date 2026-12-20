-- =============================================================================
-- Suíte 8 — Open Finance (formato Belvo/Nubank)
--   data de início 01/11/2026; cartão fecha 18 / vence 25
--   • compra parcelada anterior ao início → abertura só com parcelas ≥ nov/26
--   • compra anterior já quitada → 'anterior'
--   • compra nova à vista (mapa de categoria) e parcelada com parcela faltando
--   • crédito na fatura, pagamento de fatura (cartão) + espelho na conta
--   • conta: abertura calculada, Pix p/ conta própria, aplicação (mapa), salário
--   • idempotência, conciliação, revisão, reclassificação, permissões
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
SET financas.hoje = '2026-12-20';
SELECT financas.criar_familia('Família teste open finance') AS fam \gset
SELECT financas.configurar_familia(:'fam', '2026-11-01', ARRAY['123.456.789-00']);
SELECT financas.criar_conta(:'fam', '1.1.1', 'Banco X — conta', 'disponivel') AS cc \gset
SELECT financas.criar_cartao(:'fam', 'Banco X', 18, 25, 20000, :'cc') AS k \gset
SELECT conta_id AS kc FROM financas.cartoes WHERE id = :'k' \gset
SELECT id AS nc FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.12.1.01' \gset
SELECT id AS sal FROM financas.contas WHERE familia_id = :'fam' AND codigo = '4.01.1.01' \gset
SELECT id AS merc FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.02.1.01' \gset

-- Sincronização é só do serviço (service_role/postgres)
DO $$ BEGIN
  PERFORM financas.sincronizar_open_finance(gen_random_uuid(), 'belvo', 'x', 0, '[]');
  RAISE EXCEPTION 'authenticated conseguiu sincronizar';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE '✔ authenticated não executa sincronizar_open_finance';
END $$;
RESET ROLE;
SELECT financas.vincular_conta_externa(:'fam', 'belvo', 'CARD', :'kc', :'k');
SELECT financas.vincular_conta_externa(:'fam', 'belvo', 'CHK', :'cc');

-- ---------------------------------------------------------------------------
-- Fixture do cartão
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE _card AS SELECT jsonb_agg(x) j FROM (
  -- Loja A: 6 × 100 em 10/08/2026 (faturas set/26 … fev/27); Nubank manda todas
  SELECT jsonb_build_object('transaction_id', 'A' || n, 'amount', 100, 'type', 'OUTFLOW', 'status', 'PROCESSED',
         'description', 'LOJA A ' || n || '/6', 'date', '2026-08-10', 'transacted_at', '2026-08-10T12:00:00Z',
         'credit_card_data', jsonb_build_object('card_number', '1111', 'installment_identifier', n::text,
              'number_of_installments', 6, 'bill_forecast_date', to_char(date '2026-09-01' + make_interval(months => n-1), 'YYYY-MM'))) x
    FROM generate_series(1,6) n
  UNION ALL
  -- Loja B: 3 × 50 em 01/05/2026 (jun–ago/26) → toda quitada antes do início
  SELECT jsonb_build_object('transaction_id', 'B' || n, 'amount', 50, 'type', 'OUTFLOW', 'status', 'PROCESSED',
         'description', 'LOJA B ' || n || '/3', 'date', '2026-05-01', 'transacted_at', '2026-05-01T09:00:00Z',
         'credit_card_data', jsonb_build_object('card_number', '1111', 'installment_identifier', n::text,
              'number_of_installments', 3, 'bill_forecast_date', to_char(date '2026-06-01' + make_interval(months => n-1), 'YYYY-MM')))
    FROM generate_series(1,3) n
  UNION ALL
  -- Mercado à vista 20/11 (fatura dez/26), categoria do provedor confiável
  SELECT '{"transaction_id":"M1","amount":250,"type":"OUTFLOW","status":"PROCESSED","description":"MERCADO X",
           "date":"2026-11-20","transacted_at":"2026-11-20T10:00:00Z","category":"Food & Groceries","subcategory":"Groceries",
           "credit_card_data":{"card_number":"1111","installment_identifier":null,"number_of_installments":1,"bill_forecast_date":"2026-12"}}'::jsonb
  UNION ALL
  -- Notebook 3 × 1000 em 02/12 — provedor só mandou 1/3 e 2/3 (a 3ª é extrapolada)
  SELECT jsonb_build_object('transaction_id', 'N' || n, 'amount', 1000, 'type', 'OUTFLOW', 'status', 'PROCESSED',
         'description', 'NOTEBOOK ' || n || '/3', 'date', '2026-12-02', 'transacted_at', '2026-12-02T15:00:00Z',
         'category', 'Shopping', 'subcategory', 'Electronics',
         'credit_card_data', jsonb_build_object('card_number', '2222', 'installment_identifier', n::text,
              'number_of_installments', 3, 'bill_forecast_date', to_char(date '2026-12-01' + make_interval(months => n-1), 'YYYY-MM')))
    FROM generate_series(1,2) n
  UNION ALL
  -- Estorno parcial do mercado (crédito na fatura dez/26)
  SELECT '{"transaction_id":"E1","amount":30,"type":"INFLOW","status":"PROCESSED","description":"ESTORNO MERCADO X",
           "date":"2026-11-22","transacted_at":"2026-11-22T10:00:00Z",
           "credit_card_data":{"card_number":"1111","number_of_installments":1,"bill_forecast_date":"2026-12"}}'::jsonb
  UNION ALL
  -- Pagamento da fatura nov/26 (só a parcela 4/6 da Loja A = 100) em 25/11
  SELECT '{"transaction_id":"P1","amount":100,"type":"INFLOW","status":"PROCESSED","description":"Pagamento recebido",
           "date":"2026-11-25","transacted_at":"2026-11-25T08:00:00Z","operation_type":"PAGAMENTO_FATURA"}'::jsonb
  UNION ALL
  -- pendente: ignorada
  SELECT '{"transaction_id":"Z1","amount":999,"type":"OUTFLOW","status":"PENDING","description":"PENDENTE","date":"2026-12-19"}'::jsonb
) s;

-- ---------------------------------------------------------------------------
-- Fixture da conta (saldo informado em 20/12: 7.000)
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE _chk AS SELECT jsonb_agg(x) j FROM (VALUES
  ('{"transaction_id":"C0","amount":999,"type":"INFLOW","status":"PROCESSED","description":"Antigo","date":"2026-10-30"}'::jsonb),
  ('{"transaction_id":"C1","amount":8000,"type":"INFLOW","status":"PROCESSED","description":"Pix recebido EMPRESA Y","date":"2026-11-05","category":"Income & Payments"}'),
  ('{"transaction_id":"C2","amount":1000,"type":"OUTFLOW","status":"PROCESSED","description":"Transferência enviada pelo Pix","date":"2026-11-10",
     "category":"Gambling","counterparty":{"document_number":"123.456.789-00"}}'),
  ('{"transaction_id":"C3","amount":100,"type":"OUTFLOW","status":"PROCESSED","description":"Pagamento de fatura","date":"2026-11-25",
     "operation_type_additional_info":"PAGAMENTO_FATURA"}'),
  ('{"transaction_id":"C4","amount":500,"type":"OUTFLOW","status":"PROCESSED","description":"Aplicação em LCA","date":"2026-12-01",
     "category":"Investments & Savings","subcategory":"Fixed Income"}'),
  ('{"transaction_id":"C5","amount":45.9,"type":"OUTFLOW","status":"PROCESSED","description":"Compra no débito PADARIA","date":"2026-12-03",
     "category":"Food & Groceries","subcategory":"Groceries"}')
) v(x);

\echo '── Sincronização 1: cartão (uso informado 3.520,00) e conta (saldo 7.000,00)'
SELECT j FROM _card \gset c_
SELECT j FROM _chk \gset k_
SELECT financas.sincronizar_open_finance(:'fam', 'belvo', 'CARD', 3520, :'c_j', '2026-12-20') AS r_card \gset
SELECT financas.sincronizar_open_finance(:'fam', 'belvo', 'CHK', 7000, :'k_j', '2026-12-20') AS r_chk \gset
SELECT :'r_card'::jsonb - 'por_status' cartao, :'r_card'::jsonb->'por_status' status;
SELECT :'r_chk'::jsonb - 'por_status' conta, :'r_chk'::jsonb->'por_status' status;

\echo '── Transações externas por status'
SELECT conta_externa_id, transacao_id, status, coalesce(erro,'') erro FROM financas.transacoes_externas
 WHERE familia_id = :'fam' ORDER BY conta_externa_id, transacao_id;

\echo '── Lançamentos gerados'
SELECT l.tipo, to_char(l.data_competencia,'DD/MM/YY') comp, to_char(l.data_pagamento,'DD/MM/YY') pag, l.descricao,
       l.revisado, string_agg(c.codigo || CASE WHEN p.debito > 0 THEN ' D ' || p.debito ELSE ' C ' || p.credito END, ' | ' ORDER BY p.debito DESC) partidas
  FROM financas.lancamentos l JOIN financas.partidas p ON p.lancamento_id = l.id JOIN financas.contas c ON c.id = p.conta_id
 WHERE l.familia_id = :'fam' GROUP BY l.id ORDER BY l.data_competencia, l.numero;

\echo '── Faturas do cartão'
SELECT to_char(referencia,'MM/YY') ref, to_char(data_fechamento,'DD/MM') fecha, to_char(data_vencimento,'DD/MM') vence,
       itens, encargos, total_pago, saldo_aberto, situacao
  FROM financas.v_faturas WHERE cartao_id = :'k' ORDER BY referencia;

-- ---------------------------------------------------------------------------
-- Asserções
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE _ctx AS SELECT :'fam'::uuid fam, :'k'::uuid k, :'kc'::uuid kc, :'cc'::uuid cc,
                                 :'r_card'::jsonb rc, :'r_chk'::jsonb rk;
DO $$
DECLARE x _ctx; v numeric; n int; v_l uuid;
BEGIN
  SELECT * INTO x FROM _ctx;
  -- conciliação
  ASSERT (x.rc->>'diferenca')::numeric = 0, 'cartão não concilia: ' || x.rc::text;
  ASSERT (x.rk->>'diferenca')::numeric = 0, 'conta não concilia: ' || x.rk::text;
  ASSERT (x.rc->>'erros_nesta_execucao')::int = 0 AND (x.rk->>'erros_nesta_execucao')::int = 0, 'houve erros';
  -- pendente não entra
  ASSERT NOT EXISTS (SELECT 1 FROM financas.transacoes_externas WHERE familia_id = x.fam AND transacao_id = 'Z1'), 'PENDING gravada';
  -- Loja A: abertura com 4 parcelas (nov, dez, jan, fev) = 400 contra PL
  SELECT l.id INTO v_l FROM financas.lancamentos l WHERE l.familia_id = x.fam AND l.descricao LIKE 'Saldo de abertura — LOJA A%';
  ASSERT v_l IS NOT NULL, 'abertura da Loja A não criada';
  SELECT count(*), sum(valor) INTO n, v FROM financas.parcelas WHERE lancamento_id = v_l;
  ASSERT n = 4 AND v = 400, format('Loja A: %s parcelas, %s', n, v);
  ASSERT (SELECT data_competencia FROM financas.lancamentos WHERE id = v_l) = '2026-11-01', 'abertura fora da data de início';
  ASSERT EXISTS (SELECT 1 FROM financas.partidas p JOIN financas.contas c ON c.id = p.conta_id
                  WHERE p.lancamento_id = v_l AND c.codigo = '3.1.1.01' AND p.debito = 400), 'abertura sem PL';
  -- Loja B: anterior
  ASSERT (SELECT count(*) FROM financas.transacoes_externas WHERE familia_id = x.fam AND transacao_id LIKE 'B%' AND status = 'anterior') = 3, 'Loja B';
  -- Notebook: 3 parcelas (3ª extrapolada em fev/27), 3000, Não classificado (Shopping não está no mapa)
  SELECT l.id INTO v_l FROM financas.lancamentos l WHERE l.familia_id = x.fam AND l.descricao = 'NOTEBOOK (3x)';
  SELECT count(*), sum(p.valor) INTO n, v FROM financas.parcelas p WHERE p.lancamento_id = v_l;
  ASSERT n = 3 AND v = 3000, format('Notebook: %s parcelas, %s', n, v);
  ASSERT EXISTS (SELECT 1 FROM financas.parcelas p JOIN financas.faturas f ON f.id = p.fatura_id
                  WHERE p.lancamento_id = v_l AND p.numero = 3 AND f.referencia = '2027-02-01'), '3ª parcela fora de fev/27';
  ASSERT NOT (SELECT revisado FROM financas.lancamentos WHERE id = v_l), 'notebook deveria ficar para revisar';
  -- Mercado pelo mapa (5.02.1.01), a revisar
  ASSERT EXISTS (SELECT 1 FROM financas.lancamentos l JOIN financas.partidas p ON p.lancamento_id = l.id
                   JOIN financas.contas c ON c.id = p.conta_id
                  WHERE l.familia_id = x.fam AND l.descricao = 'MERCADO X' AND c.codigo = '5.02.1.01' AND NOT l.revisado), 'mercado/mapa';
  -- pagamento: 1 lançamento, lado da conta espelho
  ASSERT (SELECT count(*) FROM financas.lancamentos WHERE familia_id = x.fam AND tipo = 'pagamento_fatura') = 1, 'pagamento duplicado';
  ASSERT (SELECT status FROM financas.transacoes_externas WHERE familia_id = x.fam AND transacao_id = 'C3') = 'espelho', 'C3 não é espelho';
  ASSERT (SELECT situacao FROM financas.v_faturas WHERE cartao_id = x.k AND referencia = '2026-11-01') = 'paga', 'fatura nov não quitada';
  -- Pix para CPF próprio → 1.1.3.03, revisado
  ASSERT EXISTS (SELECT 1 FROM financas.transacoes_externas t JOIN financas.partidas p ON p.lancamento_id = t.lancamento_id
                   JOIN financas.contas c ON c.id = p.conta_id JOIN financas.lancamentos l ON l.id = t.lancamento_id
                  WHERE t.familia_id = x.fam AND t.transacao_id = 'C2' AND c.codigo = '1.1.3.03' AND l.revisado), 'Pix próprio';
  -- aplicação → 1.2.1.01 (mapa vale para investimentos mesmo na conta)
  ASSERT EXISTS (SELECT 1 FROM financas.transacoes_externas t JOIN financas.partidas p ON p.lancamento_id = t.lancamento_id
                   JOIN financas.contas c ON c.id = p.conta_id
                  WHERE t.familia_id = x.fam AND t.transacao_id = 'C4' AND c.codigo = '1.2.1.01'), 'aplicação';
  -- débito na conta NÃO usa o mapa (categorias do provedor pouco confiáveis no Pix/débito)
  ASSERT EXISTS (SELECT 1 FROM financas.transacoes_externas t JOIN financas.partidas p ON p.lancamento_id = t.lancamento_id
                   JOIN financas.contas c ON c.id = p.conta_id
                  WHERE t.familia_id = x.fam AND t.transacao_id = 'C5' AND c.codigo = '5.12.1.01'), 'débito usou o mapa';
  -- abertura da conta = 7000 − (8000 − 1000 − 100 − 500 − 45,90) = 645,90
  ASSERT EXISTS (SELECT 1 FROM financas.lancamentos l JOIN financas.partidas p ON p.lancamento_id = l.id
                  WHERE l.familia_id = x.fam AND l.tipo = 'abertura' AND p.conta_id = x.cc AND p.debito = 645.90), 'abertura conta';
  -- razão do cartão = Σ faturas
  SELECT saldo INTO v FROM financas.saldos(x.fam, '2099-12-31') WHERE conta_id = x.kc;
  ASSERT v = (SELECT sum(saldo_aberto) FROM financas.v_faturas WHERE cartao_id = x.k), 'razão ≠ faturas';
  RAISE NOTICE '✔ OF1: carga inicial — aberturas, parcelas, espelho, Pix próprio, mapa e conciliação (cartão 3.520 / conta 7.000)';
END $$;

\echo '── Sincronização 2: mesmo lote + parcela 3/3 do notebook + nova compra (idempotência)'
SELECT (j || jsonb_build_array(
  jsonb_build_object('transaction_id','N3','amount',1000,'type','OUTFLOW','status','PROCESSED','description','NOTEBOOK 3/3',
    'date','2026-12-02','transacted_at','2026-12-02T15:00:00Z',
    'credit_card_data', jsonb_build_object('card_number','2222','installment_identifier','3','number_of_installments',3,'bill_forecast_date','2027-02')),
  '{"transaction_id":"M2","amount":80,"type":"OUTFLOW","status":"PROCESSED","description":"MERCADO X","date":"2026-12-15",
    "transacted_at":"2026-12-15T10:00:00Z","credit_card_data":{"card_number":"1111","number_of_installments":1,"bill_forecast_date":"2026-12"}}'::jsonb
  )) j FROM _card \gset c2_
SELECT financas.sincronizar_open_finance(:'fam', 'belvo', 'CARD', 3600, :'c2_j', '2026-12-20') AS r_card2 \gset
SELECT financas.sincronizar_open_finance(:'fam', 'belvo', 'CHK', 7000, :'k_j', '2026-12-20') AS r_chk2 \gset
SELECT :'r_card2'::jsonb - 'por_status' cartao, :'r_chk2'::jsonb - 'por_status' conta;
UPDATE _ctx SET rc = :'r_card2'::jsonb, rk = :'r_chk2'::jsonb;
DO $$
DECLARE x _ctx;
BEGIN
  SELECT * INTO x FROM _ctx;
  ASSERT (x.rc->>'diferenca')::numeric = 0 AND (x.rk->>'diferenca')::numeric = 0, 'não concilia após 2ª sync';
  ASSERT (SELECT count(*) FROM financas.lancamentos WHERE familia_id = x.fam AND descricao = 'NOTEBOOK (3x)') = 1, 'notebook duplicado';
  ASSERT (SELECT status FROM financas.transacoes_externas WHERE familia_id = x.fam AND transacao_id = 'N3') = 'lancada', 'N3 não vinculada';
  ASSERT (SELECT count(*) FROM financas.lancamentos WHERE familia_id = x.fam AND descricao = 'MERCADO X') = 2, 'M2';
  -- M2 aprendeu com o histórico? Ainda não: M1 não foi revisado → sugestão vem do mapa (sem cat. → Não classificado)
  ASSERT EXISTS (SELECT 1 FROM financas.transacoes_externas t JOIN financas.partidas p ON p.lancamento_id = t.lancamento_id
                   JOIN financas.contas c ON c.id = p.conta_id
                  WHERE t.familia_id = x.fam AND t.transacao_id = 'M2' AND c.codigo = '5.12.1.01'), 'M2 aprendeu de não revisado';
  RAISE NOTICE '✔ OF2: reenvio idempotente; parcela tardia só vincula; histórico não revisado não ensina';
END $$;

GRANT SELECT ON _ctx TO authenticated;
\echo '── Revisão pelo app (authenticated)'
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
SELECT (financas.inicio(:'fam')->'para_revisar')::int AS para_revisar_antes;
-- revisa o mercado (M1 e M2: aceita a conta sugerida para M1; M2 reclassifica para mercado)
SELECT financas.marcar_revisado(array_agg(lancamento_id)) FROM financas.transacoes_externas
 WHERE familia_id = :'fam' AND transacao_id = 'M1';
SELECT financas.reclassificar_lancamentos(array_agg(lancamento_id), :'merc') FROM financas.transacoes_externas
 WHERE familia_id = :'fam' AND transacao_id = 'M2';
-- salário (Não classificado) → receita: permitido a partir de 5.12.1.01
SELECT financas.reclassificar_lancamentos(array_agg(lancamento_id), :'sal') FROM financas.transacoes_externas
 WHERE familia_id = :'fam' AND transacao_id = 'C1';
SELECT (financas.inicio(:'fam')->'para_revisar')::int AS para_revisar_depois,
       (SELECT msg FROM jsonb_to_recordset(financas.inicio(:'fam')->'alertas') a(tipo text, msg text) WHERE tipo = 'revisar') alerta;
DO $$
DECLARE f uuid := (SELECT fam FROM _ctx); s record;
BEGIN
  ASSERT (SELECT bool_and(l.revisado) FROM financas.transacoes_externas t JOIN financas.lancamentos l ON l.id = t.lancamento_id
           WHERE t.familia_id = f AND t.transacao_id IN ('M1','M2','C1')), 'revisão não marcada';
  SELECT * INTO s FROM financas.sugerir_conta(f, 'MERCADO X');
  ASSERT s.conta_id = (SELECT id FROM financas.contas WHERE familia_id = f AND codigo = '5.02.1.01'), 'sugestão não aprendeu';
  -- Não classificado → PL continua proibido
  BEGIN
    PERFORM financas.reclassificar_lancamentos(ARRAY(SELECT lancamento_id FROM financas.transacoes_externas
                                                       WHERE familia_id = f AND transacao_id = 'C5'),
                                               (SELECT id FROM financas.contas WHERE familia_id = f AND codigo = '3.1.1.01'));
    RAISE EXCEPTION 'reclassificou para PL';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM = 'reclassificou para PL' THEN RAISE; END IF;
  END;
  RAISE NOTICE '✔ OF3: marcar_revisado, reclassificar a partir de Não classificado, alerta revisar e aprendizado só de revisados';
END $$;
RESET ROLE;
