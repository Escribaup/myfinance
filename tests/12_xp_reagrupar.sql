-- =============================================================================
-- Suíte 12 — Reagrupamento tolerante de parcelas XP (0014)
--   • 1ª parcela com centavos a mais e data +1 dia, descrições com cidade/BR
--     → um único lançamento, sem parcelas extrapoladas em dobro
--   • duas compras idênticas no mesmo dia (2x) → dois lançamentos
--   • parcela que chega numa sync posterior entra no lançamento existente
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
SET financas.hoje = '2026-12-20';
SELECT financas.criar_familia('Família teste XP 2') AS fam \gset
SELECT financas.configurar_familia(:'fam', '2026-11-01', ARRAY['111.222.333-44']);
SELECT financas.criar_conta(:'fam', '1.1.1', 'XP — conta', 'disponivel') AS cc \gset
SELECT financas.criar_cartao(:'fam', 'XP Infinite', 9, 15, 50000, :'cc') AS k \gset
SELECT conta_id AS kc FROM financas.cartoes WHERE id = :'k' \gset
RESET ROLE;
SELECT financas.vincular_conta_externa(:'fam', 'belvo', 'XP-K', :'kc', :'k');
UPDATE financas.contas_externas SET modo_fatura = 'vencimento' WHERE familia_id = :'fam' AND conta_externa_id = 'XP-K';

SELECT financas._stage_belvo(:'fam', 'XP-K', '[
  {"transaction_id":"L1","amount":337.17,"type":"OUTFLOW","description":"LOJAELECT","date":"2026-11-22",
   "accounting_date":"2026-11-23","credit_card_data":{"installment_identifier":1,"number_of_installments":3,"bill_due_date":"2026-12-15"}},
  {"transaction_id":"L2","amount":337.10,"type":"OUTFLOW","description":"LOJAELECT                CURITIBA     BR","date":"2026-11-21",
   "accounting_date":"2026-12-22","credit_card_data":{"installment_identifier":2,"number_of_installments":3}},
  {"transaction_id":"D1","amount":50,"type":"OUTFLOW","description":"LOJA DUPLA","date":"2026-11-10",
   "accounting_date":"2026-11-10","credit_card_data":{"installment_identifier":1,"number_of_installments":2,"bill_due_date":"2026-12-15"}},
  {"transaction_id":"D2","amount":50,"type":"OUTFLOW","description":"LOJA DUPLA","date":"2026-11-10",
   "accounting_date":"2026-11-10","credit_card_data":{"installment_identifier":1,"number_of_installments":2,"bill_due_date":"2026-12-15"}}
]');
SELECT financas.sincronizar_open_finance(:'fam', 'belvo', 'XP-K', NULL, '[]', '2026-12-20') AS r1 \gset

-- parcela 3/3 chega depois
SELECT financas._stage_belvo(:'fam', 'XP-K', '[
  {"transaction_id":"L3","amount":337.10,"type":"OUTFLOW","description":"LOJAELECT                CURITIBA     BR","date":"2026-11-21",
   "accounting_date":"2027-01-22","credit_card_data":{"installment_identifier":3,"number_of_installments":3}}
]');
SELECT financas.sincronizar_open_finance(:'fam', 'belvo', 'XP-K', NULL, '[]', '2026-12-20') AS r2 \gset

CREATE TEMP TABLE _c12 AS SELECT :'fam'::uuid fam, :'k'::uuid k, :'r1'::jsonb r1, :'r2'::jsonb r2;
DO $$
DECLARE c record; v_l uuid;
BEGIN
  SELECT * INTO c FROM _c12;
  ASSERT (c.r1->>'erros_nesta_execucao')::int = 0 AND (c.r2->>'erros_nesta_execucao')::int = 0, format('erros: %s %s', c.r1, c.r2);
  ASSERT (SELECT count(DISTINCT lancamento_id) FROM financas.transacoes_externas
           WHERE familia_id = c.fam AND transacao_id IN ('L1','L2','L3')) = 1, 'LOJAELECT deveria ser um único lançamento';
  SELECT lancamento_id INTO v_l FROM financas.transacoes_externas WHERE familia_id = c.fam AND transacao_id = 'L1';
  ASSERT (SELECT count(*) FROM financas.parcelas WHERE lancamento_id = v_l) = 3, 'LOJAELECT deveria ter 3 parcelas';
  ASSERT (SELECT sum(debito) FROM financas.partidas WHERE lancamento_id = v_l) = 1011.37,
         'total LOJAELECT: ' || (SELECT sum(debito) FROM financas.partidas WHERE lancamento_id = v_l);
  ASSERT (SELECT count(DISTINCT lancamento_id) FROM financas.transacoes_externas
           WHERE familia_id = c.fam AND transacao_id IN ('D1','D2')) = 2, 'compras iguais no mesmo dia deveriam ser 2 lançamentos';
  ASSERT (SELECT sum(p.debito) FROM financas.partidas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
           WHERE l.familia_id = c.fam AND l.tipo = 'compra_cartao') = 1211.37, 'total geral de compras';
  RAISE NOTICE '✔ XP: reagrupamento tolerante (centavos, ±1 dia, descrição), compras gêmeas e parcela tardia ok';
END $$;

