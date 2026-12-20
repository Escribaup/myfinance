-- =============================================================================
-- Critérios 4 e 5 — parcelamento (edição, antecipação), fatura (fechamento,
-- vencimento, pagamento parcial, rotativo, encargos) e estorno de compra.
-- Invariante verificado em todas as etapas:
--   saldo da conta do cartão (razão) = Σ saldo_aberto das faturas (sub-razão)
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
SET financas.hoje = '2027-01-05';
SELECT financas.criar_familia('Família teste cartão') AS fam \gset
SELECT id AS cc   FROM financas.contas WHERE familia_id = :'fam' AND codigo = '1.1.1.01' \gset
SELECT id AS merc FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.02.1.01' \gset
SELECT id AS tv   FROM financas.contas WHERE familia_id = :'fam' AND codigo = '1.2.2.03' \gset
SELECT id AS juros FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.10.1.01' \gset
SELECT id AS sal  FROM financas.contas WHERE familia_id = :'fam' AND codigo = '4.01.1.01' \gset
-- Cartão que vence ANTES do fechamento no calendário (fecha 25, vence 5 do mês seguinte)
SELECT financas.criar_cartao(:'fam', 'Black', 25, 5, 10000, :'cc') AS k \gset
SELECT conta_id AS kc FROM financas.cartoes WHERE id = :'k' \gset
SELECT financas.lancar_rapido(:'fam', 20000, :'sal', :'cc', 'Salário', '2026-11-05');

CREATE TEMP TABLE _k AS SELECT :'fam'::uuid fam, :'k'::uuid k, :'kc'::uuid kc;
CREATE OR REPLACE FUNCTION pg_temp.concilia() RETURNS void LANGUAGE plpgsql AS $$
DECLARE r _k; a numeric; b numeric;
BEGIN
  SELECT * INTO r FROM _k;
  SELECT saldo INTO a FROM financas.saldos(r.fam, '2099-12-31') WHERE conta_id = r.kc;
  SELECT sum(saldo_aberto) INTO b FROM financas.v_faturas WHERE cartao_id = r.k;
  ASSERT a = b, format('razão do cartão %s ≠ Σ faturas %s', a, b);
END $$;

-- Compras
-- fatura dez (fecha 25/11, vence 05/12)
SELECT financas.compra_cartao(:'k', '2026-11-24', 'Mercado', 1000, :'merc') AS c1 \gset
-- vai p/ jan
SELECT financas.compra_cartao(:'k', '2026-11-25', 'Mercado no dia do fechamento', 100, :'merc') AS c2 \gset
-- 333,34 + 333,33 + 333,33
SELECT financas.compra_cartao(:'k', '2026-11-26', 'TV', 1000, :'tv', 3) AS c3 \gset
-- 4 × 300
SELECT financas.compra_cartao(:'k', '2026-12-10', 'Geladeira', 1200, :'tv', 4) AS c4 \gset

\echo '── Faturas após compras'
SELECT to_char(referencia,'MM/YY') ref, to_char(data_fechamento,'DD/MM/YY') fecha, to_char(data_vencimento,'DD/MM/YY') vence,
       saldo_anterior, itens, encargos, total_fatura, total_pago, saldo_aberto, situacao
  FROM financas.v_faturas WHERE cartao_id = :'k' ORDER BY referencia;
\echo '── Parcelas da TV (resto de centavos na 1ª)'
SELECT numero, total_parcelas, valor, to_char(f.referencia,'MM/YY') fatura FROM financas.parcelas p JOIN financas.faturas f ON f.id = p.fatura_id
 WHERE lancamento_id = :'c3' ORDER BY numero;
SELECT pg_temp.concilia();

-- Pagamento PARCIAL da fatura dez (total 1.000): paga 400 em 05/12 → 600 no rotativo
SELECT id AS f_dez FROM financas.faturas WHERE cartao_id = :'k' AND referencia = '2026-12-01' \gset
SELECT id AS f_jan FROM financas.faturas WHERE cartao_id = :'k' AND referencia = '2027-01-01' \gset
SELECT id AS f_fev FROM financas.faturas WHERE cartao_id = :'k' AND referencia = '2027-02-01' \gset
SELECT id AS f_mar FROM financas.faturas WHERE cartao_id = :'k' AND referencia = '2027-03-01' \gset
SELECT id AS f_abr FROM financas.faturas WHERE cartao_id = :'k' AND referencia = '2027-04-01' \gset
SELECT financas.pagar_fatura(:'f_dez', 400, '2026-12-05', :'cc');
-- Juros + IOF do rotativo cobrados na fatura de janeiro
SELECT financas.lancar_encargo(:'f_jan', :'juros', 72.30, '2026-12-25', 'Juros do rotativo');
SELECT pg_temp.concilia();

\echo '── Após pagamento parcial + juros (hoje = 05/01/2027)'
SELECT to_char(referencia,'MM/YY') ref, saldo_anterior, itens, encargos, total_fatura, total_pago, saldo_aberto, rolado, situacao
  FROM financas.v_faturas WHERE cartao_id = :'k' ORDER BY referencia;

-- Edição de parcelas: ajuste com soma errada deve falhar no COMMIT
\set ON_ERROR_STOP 0
\echo '── E1: ajustar parcelas da geladeira para soma 1.100 (≠ 1.200) → deve falhar'
SELECT financas.ajustar_parcelas(:'c4', ARRAY[300,300,300,200]::numeric[]);
\echo '── E2: mover parcela para fatura já paga (dez) → deve falhar'
SELECT financas.mover_parcela((SELECT id FROM financas.parcelas WHERE lancamento_id = :'c4' AND numero = 4), :'f_dez');
\set ON_ERROR_STOP 1
-- Ajuste válido (mesma soma) e movimentação válida
SELECT financas.ajustar_parcelas(:'c4', ARRAY[400,300,300,200]::numeric[]);
SELECT pg_temp.concilia();

-- Antecipação: 2 últimas parcelas da geladeira para a fatura de jan, desconto de 25,00
SELECT financas.antecipar_parcelas(:'c4', 2, :'f_jan', 25, NULL, '2027-01-05') AS n_antec \gset
SELECT pg_temp.concilia();
\echo '── Parcelas da geladeira após antecipação'
SELECT numero, valor, antecipada, to_char(f.referencia,'MM/YY') fatura FROM financas.parcelas p JOIN financas.faturas f ON f.id = p.fatura_id
 WHERE lancamento_id = :'c4' ORDER BY numero;

-- Estorno da compra da TV (3x) — nenhuma parcela paga ainda; crédito na próxima fatura em aberto
SELECT financas.estornar(:'c3', 'Devolução da TV', '2027-01-05') AS e3 \gset
SELECT pg_temp.concilia();

\echo '── Faturas finais'
SELECT to_char(referencia,'MM/YY') ref, saldo_anterior, itens, encargos, total_fatura, total_pago, saldo_aberto, rolado, situacao
  FROM financas.v_faturas WHERE cartao_id = :'k' ORDER BY referencia;
\echo '── Itens da fatura de janeiro (drill-down)'
SELECT origem, descricao, numero, total_parcelas, antecipada, valor FROM financas.v_fatura_itens WHERE fatura_id = :'f_jan' ORDER BY origem, descricao, numero;

CREATE TEMP TABLE _t AS SELECT :'f_dez'::uuid dez, :'f_jan'::uuid jan, :'f_fev'::uuid fev, :'f_mar'::uuid mar, :'f_abr'::uuid abr, :n_antec::int n_antec;
DO $$
DECLARE t _t; k _k; v numeric;
BEGIN
  SELECT * INTO t FROM _t; SELECT * INTO k FROM _k;
  ASSERT (SELECT data_fechamento FROM financas.faturas WHERE id = t.dez) = '2026-11-25'
     AND (SELECT data_vencimento FROM financas.faturas WHERE id = t.dez) = '2026-12-05', 'datas fatura dez';
  ASSERT (SELECT data_fechamento FROM financas.faturas WHERE id = t.jan) = '2026-12-25'
     AND (SELECT data_vencimento FROM financas.faturas WHERE id = t.jan) = '2027-01-05', 'datas fatura jan';
  RAISE NOTICE '✔ fechamento 25 / vencimento 5 do mês seguinte calculados corretamente';
  ASSERT (SELECT count(*) FROM financas.parcelas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
           WHERE l.descricao LIKE 'Mercado no dia%' AND p.fatura_id = t.jan) = 1, 'compra no dia do fechamento deveria ir p/ jan';
  RAISE NOTICE '✔ compra no dia do fechamento entra na fatura seguinte';
  ASSERT (SELECT array_agg(p.valor ORDER BY p.numero) FROM financas.parcelas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
           WHERE l.descricao LIKE 'TV%' AND l.tipo = 'compra_cartao') = ARRAY[333.34,333.33,333.33]::numeric[], 'centavos TV';
  RAISE NOTICE '✔ 1.000 em 3x = 333,34 + 333,33 + 333,33';
  ASSERT (SELECT rolado FROM financas.v_faturas WHERE id = t.dez), 'dez deveria ter rolado ao rotativo';
  ASSERT (SELECT situacao FROM financas.v_faturas WHERE id = t.dez) = 'rolada_rotativo', 'situação dez';
  ASSERT (SELECT saldo_anterior FROM financas.v_faturas WHERE id = t.jan) = 600, 'saldo anterior jan = 600';
  ASSERT (SELECT encargos FROM financas.v_faturas WHERE id = t.jan) = 72.30 - 25, 'encargos jan = juros 72,30 − desconto 25';
  RAISE NOTICE '✔ pagamento parcial: 600 rolam como saldo anterior; juros e desconto entram como encargos';
  ASSERT (SELECT sum(valor) FROM financas.parcelas p JOIN financas.lancamentos l ON l.id = p.lancamento_id WHERE l.descricao LIKE 'Geladeira%') = 1200, 'soma geladeira';
  ASSERT t.n_antec = 2, 'antecipou 2 parcelas';
  ASSERT (SELECT count(*) FROM financas.parcelas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
           WHERE l.descricao LIKE 'Geladeira%' AND p.fatura_id = t.jan AND p.antecipada AND p.numero IN (3,4)) = 2, 'parcelas 3 e 4 em jan';
  RAISE NOTICE '✔ edição de parcelas (soma preservada), bloqueio em fatura paga, antecipação das últimas com desconto';
  ASSERT (SELECT estornado FROM financas.lancamentos WHERE descricao LIKE 'TV%' AND tipo = 'compra_cartao'), 'TV estornada';
  SELECT saldo INTO v FROM financas.saldos(k.fam, '2099-12-31') WHERE conta_id = k.kc;
  -- 1000 + 100 + 1200 − 400 + 72,30 − 25 (TV: +1000 −1000) = 1.947,30
  ASSERT v = 1947.30, format('saldo cartão = %s', v);
  ASSERT (SELECT valor FROM financas.balanco(k.fam, '2099-12-31') WHERE codigo = 'T.CHK') = 0, 'balanço fecha';
  RAISE NOTICE '✔ estorno de compra parcelada: crédito na fatura, razão = Σ faturas = 1.947,30; balanço fecha';
END $$;
RESET ROLE;
