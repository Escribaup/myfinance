-- =============================================================================
-- Suíte 9 — Ajustes da carga real (0011)
--   • parcelas com descrição e cartão virtual diferentes viram UMA compra
--   • _stage_belvo grava sem processar; sincronizar com '[]' processa o estágio
--   • pagamento antecipado (antes do fechamento) abate a fatura mais antiga
--   • _stage_belvo é só do serviço
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000b';
SET financas.hoje = '2026-12-20';
SELECT financas.criar_familia('Família teste ajustes') AS fam \gset
SELECT financas.configurar_familia(:'fam', '2026-11-01', ARRAY['111.222.333-44']);
SELECT financas.criar_conta(:'fam', '1.1.1', 'Banco Y — conta', 'disponivel') AS cc \gset
SELECT financas.criar_cartao(:'fam', 'Banco Y', 18, 25, 10000, :'cc') AS k \gset
SELECT conta_id AS kc FROM financas.cartoes WHERE id = :'k' \gset

DO $$ BEGIN
  PERFORM financas._stage_belvo(gen_random_uuid(), 'x', '[]');
  RAISE EXCEPTION 'authenticated conseguiu usar _stage_belvo';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE '✔ authenticated não executa _stage_belvo';
END $$;
RESET ROLE;
SELECT financas.vincular_conta_externa(:'fam', 'belvo', 'CARD9', :'kc', :'k');

-- Página 1 da Belvo: compra de nov e parcela 1/2 (descrição e cartão virtual de um jeito)
SELECT financas._stage_belvo(:'fam', 'CARD9', '[
  {"transaction_id":"C1","amount":500,"type":"OUTFLOW","description":"LOJA NOV","date":"2026-11-05","transacted_at":"2026-11-05T10:00:00Z",
   "credit_card_data":{"card_number":"1111","number_of_installments":1,"bill_forecast_date":"2026-11"}},
  {"transaction_id":"I1","amount":200,"type":"OUTFLOW","description":"AMAZON MARKETPLACE 1/2","date":"2026-12-01","transacted_at":"2026-12-01T09:00:00Z",
   "credit_card_data":{"card_number":"0302","installment_identifier":"1","number_of_installments":2,"bill_forecast_date":"2026-12"}},
  {"transaction_id":"P1","amount":500,"type":"INFLOW","description":"Pagamento recebido","date":"2026-11-13","transacted_at":"2026-11-13T08:00:00Z",
   "operation_type":"PAGAMENTO_FATURA","credit_card_data":{"bill_forecast_date":"2026-11"}}
]') AS n1 \gset
-- Página 2: compra de dez, parcela 2/2 (outra descrição, outro cartão virtual) e pagamento antecipado de dez
SELECT financas._stage_belvo(:'fam', 'CARD9', '[
  {"transaction_id":"C2","amount":300,"type":"OUTFLOW","description":"LOJA DEZ","date":"2026-11-25","transacted_at":"2026-11-25T10:00:00Z",
   "credit_card_data":{"card_number":"1111","number_of_installments":1,"bill_forecast_date":"2026-12"}},
  {"transaction_id":"I2","amount":200,"type":"OUTFLOW","description":"AMZN MKTP 2/2","date":"2026-12-01","transacted_at":"2026-12-01T09:00:00Z",
   "credit_card_data":{"card_number":"0417","installment_identifier":"2","number_of_installments":2,"bill_forecast_date":"2027-01"}},
  {"transaction_id":"P2","amount":300,"type":"INFLOW","description":"Pagamento recebido","date":"2026-12-15","transacted_at":"2026-12-15T08:00:00Z",
   "operation_type":"PAGAMENTO_FATURA","credit_card_data":{"bill_forecast_date":"2026-12"}},
  {"transaction_id":"P1","amount":500,"type":"INFLOW","description":"Pagamento recebido","date":"2026-11-13","transacted_at":"2026-11-13T08:00:00Z",
   "operation_type":"PAGAMENTO_FATURA"}
]') AS n2 \gset

CREATE TEMP TABLE _c9 AS SELECT :n1::int n1, :n2::int n2, :'k'::uuid k;
DO $$ DECLARE c record; BEGIN
  SELECT * INTO c FROM _c9;
  ASSERT c.n1 = 3 AND c.n2 = 3, format('estágio deveria gravar 3 + 3 (repetida ignorada), gravou %s + %s', c.n1, c.n2);
  ASSERT (SELECT count(*) FROM financas.transacoes_externas WHERE conta_externa_id = 'CARD9' AND status = 'pendente') = 6,
         'tudo deveria ficar pendente no estágio';
  ASSERT (SELECT count(DISTINCT grupo) FROM financas.transacoes_externas WHERE conta_externa_id = 'CARD9' AND transacao_id IN ('I1','I2')) = 1,
         'parcelas com descrição/cartão diferentes deveriam formar um só grupo';
  RAISE NOTICE '✔ estágio: 6 pendentes, parcelas no mesmo grupo';
END $$;

ALTER TABLE _c9 ADD COLUMN r jsonb;
UPDATE _c9 SET r = financas.sincronizar_open_finance(:'fam', 'belvo', 'CARD9', 400, '[]');
DO $$
DECLARE r jsonb := (SELECT r FROM _c9); k uuid := (SELECT k FROM _c9);
BEGIN
  ASSERT (r->>'erros_nesta_execucao')::int = 0, 'erros: ' || r::text;
  ASSERT (r->>'diferenca')::numeric = 0, 'conciliação: ' || r::text;
  ASSERT (SELECT count(*) FROM financas.lancamentos l JOIN financas.transacoes_externas x ON x.lancamento_id = l.id
           WHERE x.conta_externa_id = 'CARD9' AND x.transacao_id IN ('I1','I2') AND l.tipo = 'compra_cartao') = 2
     AND (SELECT count(DISTINCT lancamento_id) FROM financas.transacoes_externas WHERE conta_externa_id = 'CARD9' AND transacao_id IN ('I1','I2')) = 1,
         'parcelas deveriam virar uma única compra';
  -- pagamento de 13/11 (antes do fechamento de 18/11) abate a fatura nov/26
  ASSERT (SELECT f.referencia FROM financas.lancamentos l JOIN financas.faturas f ON f.id = l.fatura_id
            JOIN financas.transacoes_externas x ON x.lancamento_id = l.id WHERE x.conta_externa_id = 'CARD9' AND x.transacao_id = 'P1') = '2026-11-01',
         'pagamento antecipado de 13/11 deveria ir para a fatura 11/2026';
  ASSERT (SELECT f.referencia FROM financas.lancamentos l JOIN financas.faturas f ON f.id = l.fatura_id
            JOIN financas.transacoes_externas x ON x.lancamento_id = l.id WHERE x.conta_externa_id = 'CARD9' AND x.transacao_id = 'P2') = '2026-12-01',
         'pagamento de 15/12 deveria ir para a fatura 12/2026';
  ASSERT (SELECT total_fatura - total_pago FROM financas.v_faturas_base WHERE cartao_id = k AND referencia = '2026-11-01') = 0,
         'fatura 11/2026 deveria estar quitada';
  ASSERT (SELECT total_fatura - total_pago FROM financas.v_faturas_base WHERE cartao_id = k AND referencia = '2026-12-01') = 200,
         'fatura 12/2026 deveria ficar com 200 em aberto (500 − 300)';
  RAISE NOTICE '✔ pagamentos FIFO, parcelas agrupadas, conciliação zerada: %', r;
END $$;
