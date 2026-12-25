-- =============================================================================
-- CASO DE TESTE B (gabarito obrigatório) — executado como usuário autenticado,
-- passando por RLS e pelas mesmas RPCs que o app usa.
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
SET datestyle = 'ISO, DMY';
SET lc_numeric = 'C';
SET financas.hoje = '2026-12-31';   -- data-base do relatório do caso B

SELECT financas.criar_familia('Família Moreira (caso B)') AS fam \gset
SELECT id AS cc   FROM financas.contas WHERE familia_id = :'fam' AND codigo = '1.1.1.01' \gset
SELECT id AS pl0  FROM financas.contas WHERE familia_id = :'fam' AND codigo = '3.1.1.01' \gset
SELECT id AS bens FROM financas.contas WHERE familia_id = :'fam' AND codigo = '1.2.2.03' \gset
SELECT id AS merc FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.02.1.01' \gset
SELECT id AS sal  FROM financas.contas WHERE familia_id = :'fam' AND codigo = '4.01.1.01' \gset
SELECT financas.criar_cartao(:'fam', 'Teste', 20, 28, 20000, :'cc') AS cartao \gset
SELECT conta_id AS cc_cartao FROM financas.cartoes WHERE id = :'cartao' \gset

-- Saldo inicial: Conta corrente 10.000 / PL de abertura 10.000 (em 30/11/2026)
SELECT financas.registrar(jsonb_build_object(
  'familia_id', :'fam', 'tipo', 'abertura', 'data_competencia', '2026-11-30',
  'descricao', 'Saldo de abertura',
  'partidas', jsonb_build_array(jsonb_build_object('conta_id', :'cc',  'debito', 10000),
                                jsonb_build_object('conta_id', :'pl0', 'credito', 10000)))) \gset abertura_

-- 1. 15/12 notebook R$ 6.000 em 6x no cartão → Ativo imobilizado (Bens)
SELECT financas.compra_cartao(:'cartao', '2026-12-15', 'Notebook', 6000, :'bens', 6) AS l_note \gset
-- 2. 18/12 mercado R$ 600 à vista no cartão
SELECT financas.compra_cartao(:'cartao', '2026-12-18', 'Mercado', 600, :'merc', 1) AS l_merc \gset
-- 3. 05/12 salário R$ 15.000 na conta
SELECT financas.lancar_rapido(:'fam', 15000, :'sal', :'cc', 'Salário', '2026-12-05') AS l_sal \gset
-- 4. 28/12 pagamento da fatura de dezembro (1.000 + 600 = 1.600)
SELECT id AS fat_dez FROM financas.faturas WHERE cartao_id = :'cartao' AND referencia = '2026-12-01' \gset
SELECT financas.pagar_fatura(:'fat_dez', 1600, '2026-12-28', :'cc') AS l_pag \gset

\echo '── Lançamentos (Σ D = Σ C por lançamento) ──'
SELECT l.numero AS "#", to_char(l.data_competencia,'DD/MM/YYYY') AS competencia,
       to_char(l.data_pagamento,'DD/MM/YYYY') AS pagamento, l.tipo, l.descricao,
       sum(p.debito) AS debitos, sum(p.credito) AS creditos
  FROM financas.lancamentos l JOIN financas.partidas p ON p.lancamento_id = l.id
 WHERE l.familia_id = :'fam' GROUP BY l.id ORDER BY l.numero;

\echo '── Faturas ──'
SELECT to_char(referencia,'MM/YYYY') ref, to_char(data_fechamento,'DD/MM/YYYY') fecha,
       to_char(data_vencimento,'DD/MM/YYYY') vence, saldo_anterior, itens, encargos, total_fatura, total_pago, saldo_aberto
  FROM financas.v_faturas WHERE familia_id = :'fam' ORDER BY referencia;

\echo '── Balanço em 31/12/2026 ──'
SELECT secao, codigo, repeat('  ', greatest(nivel-1,0)) || nome AS conta, valor
  FROM financas.balanco(:'fam', '2026-12-31') WHERE valor <> 0 OR secao = 'TOTAIS';

\echo '── DRE 01/12–31/12/2026 (competência) ──'
SELECT codigo, repeat('  ', greatest(nivel-1,0)) || nome AS conta, valor FROM financas.dre(:'fam', '2026-12-01', '2026-12-31');

\echo '── Fluxo de caixa dez/2026–mai/2027 (pagamento) ──'
SELECT to_char(mes,'MM/YYYY') mes, natureza, nivel, coalesce(categoria, subgrupo, grupo, '(total)') AS linha, entradas, saidas, liquido
  FROM financas.fluxo_caixa(:'fam', '2026-12-01', '2027-05-31');

\echo '── Saldo de disponível: inicial 30/11 e final 31/12 ──'
SELECT financas.saldo_disponivel(:'fam','2026-11-30') AS inicial, financas.saldo_disponivel(:'fam','2026-12-31') AS final;

-- =============================================================================
-- ASSERTS (qualquer falha aborta com erro)
-- =============================================================================
CREATE TEMP TABLE _ctx AS SELECT :'fam'::uuid AS fam, :'cartao'::uuid AS cartao;
DO $$
DECLARE f uuid := (SELECT fam FROM _ctx); c uuid := (SELECT cartao FROM _ctx); v numeric; n int;
  function_ok int := 0;
BEGIN
  -- (a) todo lançamento balanceado
  SELECT count(*) INTO n FROM (SELECT l.id FROM financas.lancamentos l JOIN financas.partidas p ON p.lancamento_id = l.id
    WHERE l.familia_id = f GROUP BY l.id HAVING sum(p.debito) <> sum(p.credito) OR count(*) < 2) x;
  ASSERT n = 0, format('lançamentos desbalanceados: %s', n);
  RAISE NOTICE '✔ (a) todos os lançamentos balanceados';

  SELECT saldo INTO v FROM financas.saldos(f, '2026-12-31') WHERE codigo = '1.1.1.01';
  ASSERT v = 23400, format('conta corrente = %s (esperado 23400)', v);
  RAISE NOTICE '✔ (b) conta corrente = 23.400,00';

  SELECT saldo INTO v FROM financas.saldos(f, '2026-12-31') WHERE codigo = '2.1.1';
  ASSERT v = 5000, format('passivo cartão = %s', v);
  RAISE NOTICE '✔ (c) passivo cartão = 5.000,00 (parcelas 2 a 6)';

  SELECT saldo INTO v FROM financas.saldos(f, '2026-12-31') WHERE codigo = '1.2.2';
  ASSERT v = 6000, format('bens = %s', v);
  RAISE NOTICE '✔ (d) bens = 6.000,00';

  SELECT valor INTO v FROM financas.dre(f, '2026-12-01','2026-12-31') WHERE codigo = '4';
  ASSERT v = 15000, format('receita = %s', v);
  SELECT valor INTO v FROM financas.dre(f, '2026-12-01','2026-12-31') WHERE codigo = '5';
  ASSERT v = 600, format('despesa = %s', v);
  SELECT valor INTO v FROM financas.dre(f, '2026-12-01','2026-12-31') WHERE codigo = 'R';
  ASSERT v = 14400, format('resultado = %s', v);
  RAISE NOTICE '✔ (e) DRE dez: receita 15.000, despesa 600, resultado 14.400';

  SELECT valor INTO v FROM financas.balanco(f, '2026-12-31') WHERE codigo = 'T.PL';
  ASSERT v = 24400, format('PL = %s', v);
  RAISE NOTICE '✔ (f) PL = 24.400,00';

  SELECT valor INTO v FROM financas.balanco(f, '2026-12-31') WHERE codigo = 'T.A';   ASSERT v = 29400, format('ativo = %s', v);
  SELECT valor INTO v FROM financas.balanco(f, '2026-12-31') WHERE codigo = 'T.P';   ASSERT v = 5000,  format('passivo = %s', v);
  SELECT valor INTO v FROM financas.balanco(f, '2026-12-31') WHERE codigo = 'T.CHK'; ASSERT v = 0,     format('diferença = %s', v);
  RAISE NOTICE '✔ (g) Balanço: Ativo 29.400 = Passivo 5.000 + PL 24.400';

  SELECT entradas INTO v FROM financas.fluxo_caixa(f,'2026-12-01','2026-12-31') WHERE natureza='realizado' AND nivel=0;
  ASSERT v = 15000, format('entradas dez = %s', v);
  SELECT saidas INTO v FROM financas.fluxo_caixa(f,'2026-12-01','2026-12-31') WHERE natureza='realizado' AND nivel=0;
  ASSERT v = 1600, format('saídas dez = %s', v);
  SELECT saidas INTO v FROM financas.fluxo_caixa(f,'2026-12-01','2026-12-31') WHERE natureza='realizado' AND nivel=3 AND categoria='Mercado';
  ASSERT v = 600, format('saída mercado = %s', v);
  SELECT saidas INTO v FROM financas.fluxo_caixa(f,'2026-12-01','2026-12-31') WHERE natureza='realizado' AND nivel=3 AND categoria='Cartão — parcelas';
  ASSERT v = 1000, format('saída parcelas dez = %s', v);
  RAISE NOTICE '✔ (h) Fluxo dez: entradas 15.000; saídas 1.600 (Mercado 600 + Cartão — parcelas 1.000)';

  SELECT count(*) INTO n FROM financas.fluxo_caixa_detalhe(f,'2027-01-01','2027-05-31') d
    JOIN financas.categorias k ON k.id = d.categoria_id
   WHERE d.natureza='previsto' AND k.nome='Cartão — parcelas' AND d.valor = -1000;
  ASSERT n = 5, format('meses previstos com 1.000 em Cartão — parcelas: %s', n);
  -- comprometido (faturas em aberto): só parcelas; a projeção pelo histórico (0017) é testada na suíte 15
  SELECT count(*) INTO n FROM financas.fluxo_caixa_detalhe(f,'2027-01-01','2027-05-31') d
    JOIN financas.categorias k ON k.id = d.categoria_id WHERE d.natureza='previsto' AND k.nome <> 'Cartão — parcelas';
  ASSERT n = 0, 'previsto contém categorias inesperadas';
  SELECT count(*) INTO n FROM financas.fluxo_caixa_detalhe(f,'2027-06-01','2027-12-31') WHERE natureza='previsto';
  ASSERT n = 0, 'previsto após mai/2027 deveria ser vazio';
  RAISE NOTICE '✔ (i) Previsto jan–mai/2027: R$ 1.000/mês em "Cartão — parcelas"';

  SELECT count(*) INTO n FROM financas.v_faturas WHERE cartao_id = c;
  ASSERT n = 6, format('faturas geradas = %s', n);
  ASSERT (SELECT saldo_aberto FROM financas.v_faturas WHERE cartao_id = c AND referencia = '2026-12-01') = 0, 'fatura dez deveria estar quitada';
  ASSERT (SELECT situacao FROM financas.v_faturas WHERE cartao_id = c AND referencia = '2026-12-01') = 'paga', 'situação fatura dez';
  ASSERT (SELECT data_vencimento FROM financas.faturas WHERE cartao_id = c AND referencia = '2026-12-01') = '2026-12-28', 'vencimento dez';
  ASSERT (SELECT data_fechamento FROM financas.faturas WHERE cartao_id = c AND referencia = '2026-12-01') = '2026-12-20', 'fechamento dez';
  -- passivo do cartão no razão = Σ saldo em aberto das faturas (sub-razão concilia)
  ASSERT (SELECT sum(saldo_aberto) FROM financas.v_faturas WHERE cartao_id = c)
       = (SELECT saldo FROM financas.saldos(f, '2099-12-31') WHERE codigo = '2.1.1'), 'conciliação razão × faturas';
  RAISE NOTICE '✔ (j) 6 faturas (dez–mai), dez fecha 20/12, vence 28/12, paga; razão do cartão concilia com faturas';

  ASSERT (SELECT data_competencia FROM financas.lancamentos WHERE descricao LIKE 'Mercado%' AND familia_id = f) = '2026-12-18', 'competência mercado';
  ASSERT (SELECT data_pagamento   FROM financas.lancamentos WHERE descricao LIKE 'Mercado%' AND familia_id = f) = '2026-12-28', 'pagamento mercado';
  RAISE NOTICE '✔ (k) compra no cartão: competência 18/12 (DRE) × pagamento 28/12 (vencimento da fatura)';

  RAISE NOTICE '══ CASO B: 100%% APROVADO ══';
END $$;
RESET ROLE;
