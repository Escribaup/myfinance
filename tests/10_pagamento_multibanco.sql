-- =============================================================================
-- Suíte 10 — Pagamento de fatura no formato Itaú (0012)
--   • crédito "PAGAMENTO DEBITO AUTOMATICO" no cartão é pagamento, não estorno
--   • débito "Débito automático Fatura ..." (Credits & Loans / Credit Card) na
--     conta vira espelho, sem despesa duplicada
--   • pagamento só do lado da conta (sem par no cartão) vai para o cartão cuja
--     fatura em aberto tem o mesmo valor, mesmo com dois cartões na mesma conta
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
SET financas.hoje = '2026-12-20';
SELECT financas.criar_familia('Família teste Itaú') AS fam \gset
SELECT financas.configurar_familia(:'fam', '2026-11-01', ARRAY['555.666.777-88']);
SELECT financas.criar_conta(:'fam', '1.1.1', 'Itaú — conta', 'disponivel') AS cc \gset
SELECT financas.criar_cartao(:'fam', 'Itaú Black', 1, 9, 50000, :'cc') AS kb \gset
SELECT financas.criar_cartao(:'fam', 'Itaú Platinum', 5, 14, 3000, :'cc') AS kp \gset
SELECT conta_id AS kbc FROM financas.cartoes WHERE id = :'kb' \gset
SELECT conta_id AS kpc FROM financas.cartoes WHERE id = :'kp' \gset
RESET ROLE;
SELECT financas.vincular_conta_externa(:'fam', 'belvo', 'IT-CC', :'cc');
SELECT financas.vincular_conta_externa(:'fam', 'belvo', 'IT-BLACK', :'kbc', :'kb');
SELECT financas.vincular_conta_externa(:'fam', 'belvo', 'IT-PLAT', :'kpc', :'kp');

-- Black: compra 20/11 (fatura 12/2026) e pagamento por débito automático em 09/12
SELECT financas._stage_belvo(:'fam', 'IT-BLACK', '[
  {"transaction_id":"B1","amount":800,"type":"OUTFLOW","description":"LOJA BLACK","date":"2026-11-20","transacted_at":"2026-11-20T10:00:00Z",
   "operation_type":"PAGAMENTO","credit_card_data":{"card_number":"4241","bill_forecast_date":"2026-12"}},
  {"transaction_id":"BP","amount":800,"type":"INFLOW","description":"PAGAMENTO DEBITO AUTOMATICO","date":"2026-12-09","transacted_at":"2026-12-09T01:00:00Z",
   "category":"Income & Payments","subcategory":"Other","operation_type":"OUTROS","operation_type_additional_info":"PAGAMENTO DEB AUTOMATICO",
   "credit_card_data":{"card_number":"2381","bill_forecast_date":"2027-01"}}
]');
-- Platinum: compra 25/11 (fatura 12/2026); o lado do cartão não mandou o pagamento
SELECT financas._stage_belvo(:'fam', 'IT-PLAT', '[
  {"transaction_id":"P1","amount":300,"type":"OUTFLOW","description":"LOJA PLAT","date":"2026-11-25","transacted_at":"2026-11-25T10:00:00Z",
   "operation_type":"PAGAMENTO","credit_card_data":{"card_number":"9964","bill_forecast_date":"2026-12"}}
]');
-- Conta: salário, débito automático da Black e pagamento da Platinum
SELECT financas._stage_belvo(:'fam', 'IT-CC', '[
  {"transaction_id":"C1","amount":5000,"type":"INFLOW","description":"Pix recebido EMPRESA","date":"2026-11-05","category":"Income & Payments","subcategory":"Other"},
  {"transaction_id":"C2","amount":800,"type":"OUTFLOW","description":"Débito automático Fatura Person Mult Black","date":"2026-12-09",
   "category":"Credits & Loans","subcategory":"Credit Card","operation_type":"OUTROS","operation_type_additional_info":"Débito automático"},
  {"transaction_id":"C3","amount":300,"type":"OUTFLOW","description":"Pagamento de fatura Fatura Paga Itau Uniclas","date":"2026-12-01",
   "category":"Credits & Loans","subcategory":"Credit Card","operation_type":"OUTROS","operation_type_additional_info":"Pagamento de fatura"}
]');

CREATE TEMP TABLE _c10 AS SELECT :'fam'::uuid fam, :'kb'::uuid kb, :'kp'::uuid kp,
  financas.sincronizar_open_finance(:'fam', 'belvo', 'IT-BLACK', 0, '[]', '2026-12-20') rb,
  financas.sincronizar_open_finance(:'fam', 'belvo', 'IT-PLAT', 300, '[]', '2026-12-20') rp,
  financas.sincronizar_open_finance(:'fam', 'belvo', 'IT-CC', 3900, '[]', '2026-12-20') rc;

DO $$
DECLARE c record;
BEGIN
  SELECT * INTO c FROM _c10;
  ASSERT (c.rb->>'erros_nesta_execucao')::int = 0 AND (c.rp->>'erros_nesta_execucao')::int = 0
     AND (c.rc->>'erros_nesta_execucao')::int = 0, format('erros: %s %s %s', c.rb, c.rp, c.rc);
  ASSERT (SELECT l.tipo FROM financas.transacoes_externas x JOIN financas.lancamentos l ON l.id = x.lancamento_id
           WHERE x.conta_externa_id = 'IT-BLACK' AND x.transacao_id = 'BP') = 'pagamento_fatura',
         'crédito PAGAMENTO DEBITO AUTOMATICO deveria virar pagamento de fatura';
  ASSERT (SELECT status FROM financas.transacoes_externas WHERE conta_externa_id = 'IT-CC' AND transacao_id = 'C2') = 'espelho',
         'débito automático da fatura na conta deveria virar espelho';
  ASSERT (SELECT f.cartao_id FROM financas.transacoes_externas x JOIN financas.lancamentos l ON l.id = x.lancamento_id
            JOIN financas.faturas f ON f.id = l.fatura_id WHERE x.conta_externa_id = 'IT-CC' AND x.transacao_id = 'C3') = c.kp,
         'pagamento só do lado da conta deveria ir para o cartão com fatura de mesmo valor (Platinum)';
  ASSERT (SELECT count(*) FROM financas.lancamentos WHERE familia_id = c.fam AND tipo = 'encargo_cartao') = 0,
         'nenhum pagamento deveria virar crédito/estorno';
  ASSERT (c.rb->>'diferenca')::numeric = 0 AND (c.rp->>'diferenca')::numeric = 0
     AND (c.rc->>'diferenca')::numeric = 0, format('conciliação: %s %s %s', c.rb, c.rp, c.rc);
  RAISE NOTICE '✔ pagamento Itaú: cartão = pagamento, conta = espelho, cartão certo, conciliação ok';
END $$;
