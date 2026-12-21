-- =============================================================================
-- Suíte 11 — Cartão e conta no formato XP (0013, modo_fatura = 'vencimento')
--   • parcelas com a mesma `date` e valor, mas transacted_at/descrição diferentes,
--     viram UM lançamento parcelado
--   • a fatura vem de bill_due_date ou, sem ela, da accounting_date pelo fechamento
--     (bill_forecast_date é ignorada)
--   • "Pgto fatura" no cartão é pagamento; "PAGAMENTO DE FATURA" na conta é espelho
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000d';
SET financas.hoje = '2026-12-20';
SELECT financas.criar_familia('Família teste XP') AS fam \gset
SELECT financas.configurar_familia(:'fam', '2026-11-01', ARRAY['111.222.333-44']);
SELECT financas.criar_conta(:'fam', '1.1.1', 'XP — conta', 'disponivel') AS cc \gset
SELECT financas.criar_cartao(:'fam', 'XP Infinite', 7, 15, 50000, :'cc') AS k \gset
SELECT conta_id AS kc FROM financas.cartoes WHERE id = :'k' \gset
RESET ROLE;
SELECT financas.vincular_conta_externa(:'fam', 'belvo', 'XP-CC', :'cc');
SELECT financas.vincular_conta_externa(:'fam', 'belvo', 'XP-K', :'kc', :'k');
UPDATE financas.contas_externas SET modo_fatura = 'vencimento' WHERE familia_id = :'fam' AND conta_externa_id = 'XP-K';

SELECT financas._stage_belvo(:'fam', 'XP-K', '[
  {"transaction_id":"K1","amount":267.3,"type":"OUTFLOW","description":"KAKOART CWB LTDA","date":"2026-11-04","transacted_at":"2026-11-04T20:10:00Z",
   "accounting_date":"2026-11-05","category":"Home & Life","subcategory":"Professional Services","operation_type":"PAGAMENTO",
   "credit_card_data":{"installment_identifier":1,"number_of_installments":3,"bill_forecast_date":"2026-11","bill_due_date":"2026-11-15"}},
  {"transaction_id":"K2","amount":267.3,"type":"OUTFLOW","description":"KAKOART CWB LTDA","date":"2026-11-04","transacted_at":"2026-11-04T20:10:00Z",
   "accounting_date":"2026-11-16","category":"Home & Life","subcategory":"Professional Services","operation_type":"PAGAMENTO",
   "credit_card_data":{"installment_identifier":2,"number_of_installments":3,"bill_forecast_date":"2026-11","bill_due_date":"2026-12-15"}},
  {"transaction_id":"K3","amount":267.3,"type":"OUTFLOW","description":"KAKOART CWB LTDA         COLOMBO      BR","date":"2026-11-04","transacted_at":"2026-11-04T03:00:00Z",
   "accounting_date":"2026-12-15","category":"Food & Groceries","subcategory":"Restaurants","operation_type":"PAGAMENTO",
   "credit_card_data":{"installment_identifier":3,"number_of_installments":3,"bill_forecast_date":"2026-12"}},
  {"transaction_id":"S1","amount":23.9,"type":"OUTFLOW","description":"DL*SPOTIFY","date":"2026-11-30","transacted_at":"2026-11-30T21:55:00Z",
   "accounting_date":"2026-12-01","operation_type":"PAGAMENTO","credit_card_data":{"bill_forecast_date":"2026-12","bill_due_date":"2026-12-15"}},
  {"transaction_id":"A1","amount":342.1,"type":"OUTFLOW","description":"SEM*PARAR","date":"2026-10-26","transacted_at":"2026-10-26T21:50:00Z",
   "accounting_date":"2026-10-26","operation_type":"OUTROS","credit_card_data":{"bill_forecast_date":"2026-10","bill_due_date":"2026-11-15"}},
  {"transaction_id":"PP","amount":8557.82,"type":"INFLOW","description":"Pagamento de fatura","date":"2026-10-14","transacted_at":"2026-10-14T11:30:00Z",
   "category":"Credits & Loans","subcategory":"Credit Card","operation_type":"OUTROS","operation_type_additional_info":"Pagamento de fatura",
   "credit_card_data":{"bill_forecast_date":"2026-10","bill_due_date":"2026-11-15"}},
  {"transaction_id":"P1","amount":609.4,"type":"INFLOW","description":"Pagamento de fatura","date":"2026-11-13","transacted_at":"2026-11-13T11:16:00Z",
   "category":"Credits & Loans","subcategory":"Credit Card","operation_type":"OUTROS","operation_type_additional_info":"Pagamento de fatura",
   "credit_card_data":{"bill_forecast_date":"2026-11","bill_due_date":"2026-12-15"}},
  {"transaction_id":"P2","amount":291.2,"type":"INFLOW","description":"Pgto fatura","date":"2026-12-14","transacted_at":"2026-12-14T03:00:00Z",
   "category":"Credits & Loans","subcategory":"Credit Card","operation_type":"PAGAMENTO","credit_card_data":{"bill_forecast_date":"2026-12"}}
]');
SELECT financas._stage_belvo(:'fam', 'XP-CC', '[
  {"transaction_id":"C1","amount":609.4,"type":"OUTFLOW","description":"PAGAMENTO DE FATURA","date":"2026-11-13","category":"Bills & Utilities","subcategory":"Other","operation_type":"BOLETO"},
  {"transaction_id":"C2","amount":610,"type":"INFLOW","description":"Pix recebido de Fulano","date":"2026-11-13","category":"Transfers","subcategory":"Other","operation_type":"PIX",
   "counterparty":{"document_number":"11122233344"}},
  {"transaction_id":"C3","amount":291.2,"type":"OUTFLOW","description":"PAGAMENTO DE FATURA","date":"2026-12-14","category":"Bills & Utilities","subcategory":"Other","operation_type":"BOLETO"},
  {"transaction_id":"C4","amount":300,"type":"INFLOW","description":"Pix recebido de Fulano","date":"2026-12-14","category":"Transfers","subcategory":"Other","operation_type":"PIX",
   "counterparty":{"document_number":"11122233344"}}
]');

CREATE TEMP TABLE _c11 AS SELECT :'fam'::uuid fam, :'k'::uuid k,
  financas.sincronizar_open_finance(:'fam', 'belvo', 'XP-K', 267.3, '[]', '2026-12-20') rk,
  financas.sincronizar_open_finance(:'fam', 'belvo', 'XP-CC', 18.81, '[]', '2026-12-20') rc;

DO $$
DECLARE c record; v_refs text;
BEGIN
  SELECT * INTO c FROM _c11;
  ASSERT (c.rk->>'erros_nesta_execucao')::int = 0 AND (c.rc->>'erros_nesta_execucao')::int = 0, format('erros: %s %s', c.rk, c.rc);
  ASSERT (SELECT count(DISTINCT lancamento_id) FROM financas.transacoes_externas
           WHERE familia_id = c.fam AND transacao_id IN ('K1','K2','K3')) = 1,
         'as 3 parcelas XP deveriam formar um único lançamento';
  SELECT string_agg(to_char(f.referencia, 'YYYY-MM'), ',' ORDER BY p.numero) INTO v_refs
    FROM financas.parcelas p JOIN financas.faturas f ON f.id = p.fatura_id
   WHERE p.lancamento_id = (SELECT lancamento_id FROM financas.transacoes_externas WHERE familia_id = c.fam AND transacao_id = 'K1');
  ASSERT v_refs = '2026-11,2026-12,2027-01', 'faturas das parcelas: ' || coalesce(v_refs, 'nenhuma');
  ASSERT (SELECT l.tipo FROM financas.transacoes_externas x JOIN financas.lancamentos l ON l.id = x.lancamento_id
           WHERE x.familia_id = c.fam AND x.transacao_id = 'P2') = 'pagamento_fatura', '"Pgto fatura" deveria ser pagamento';
  ASSERT (SELECT status FROM financas.transacoes_externas WHERE familia_id = c.fam AND transacao_id = 'PP') = 'anterior',
         'pagamento anterior ao início deveria ficar como anterior';
  ASSERT (SELECT count(*) FROM financas.transacoes_externas WHERE familia_id = c.fam AND transacao_id IN ('C1','C3') AND status = 'espelho') = 2,
         '"PAGAMENTO DE FATURA" na conta deveria virar espelho';
  ASSERT (SELECT count(*) FROM financas.lancamentos WHERE familia_id = c.fam AND tipo = 'encargo_cartao') = 0, 'nenhum crédito/estorno esperado';
  ASSERT NOT EXISTS (SELECT 1 FROM financas.v_faturas_base f WHERE f.cartao_id = c.k AND f.referencia < '2027-01-01'
                      AND f.total_fatura <> f.total_pago), 'faturas nov e dez deveriam estar quitadas';
  ASSERT (c.rk->>'diferenca')::numeric = 0 AND (c.rc->>'diferenca')::numeric = 0, format('conciliação: %s %s', c.rk, c.rc);
  RAISE NOTICE '✔ XP: parcelas agrupadas, faturas por vencimento/lançamento, pagamentos e espelhos, conciliação ok';
END $$;
