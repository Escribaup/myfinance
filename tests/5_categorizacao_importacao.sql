-- =============================================================================
-- Critérios 8 e 13 — regras com prioridade, retroativa opcional, sugestão
-- aprendida das correções, edição em massa com log; importação OFX/CSV com
-- deduplicação e tratamento de arquivo inválido.
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
SET financas.hoje = '2026-12-31';
SELECT financas.criar_familia('Família teste categorização') AS fam \gset
SELECT id AS cc    FROM financas.contas WHERE familia_id = :'fam' AND codigo = '1.1.1.01' \gset
SELECT id AS app   FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.03.2.01' \gset
SELECT id AS deliv FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.02.2.02' \gset
SELECT id AS merc  FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.02.1.01' \gset
SELECT id AS strm  FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.06.1.02' \gset
SELECT id AS nc    FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.12.1.01' \gset
SELECT id AS sal   FROM financas.contas WHERE familia_id = :'fam' AND codigo = '4.01.1.01' \gset
SELECT financas.criar_cartao(:'fam', 'Nubank', 3, 10, 5000, :'cc') AS k \gset
SELECT conta_id AS kc FROM financas.cartoes WHERE id = :'k' \gset

-- Histórico: 3 lançamentos "UBER *TRIP" classificados como Não classificado
SELECT financas.lancar_rapido(:'fam', 25.9, :'nc', :'cc', 'UBER *TRIP 12/11', '2026-11-12');
SELECT financas.lancar_rapido(:'fam', 31.4, :'nc', :'cc', 'UBER *TRIP 15/11', '2026-11-15');
SELECT financas.lancar_rapido(:'fam', 80.0, :'nc', :'cc', 'UBER *EATS PEDIDO', '2026-11-16');

\echo '── Regras com prioridade: "UBER EATS" (10) antes de "UBER" (20)'
INSERT INTO financas.regras (familia_id, nome, prioridade, operador, padrao, conta_destino_id)
VALUES (:'fam', 'Uber Eats → Delivery', 10, 'contem', 'uber eats', :'deliv'),
       (:'fam', 'Uber → Aplicativos', 20, 'contem', 'uber', :'app') ;
SELECT id AS r_eats FROM financas.regras WHERE familia_id = :'fam' AND prioridade = 10 \gset
SELECT id AS r_uber FROM financas.regras WHERE familia_id = :'fam' AND prioridade = 20 \gset
SELECT 'UBER *EATS 123' d, c.nome, s.origem FROM financas.sugerir_conta(:'fam', 'UBER *EATS 123', 40) s JOIN financas.contas c ON c.id = s.conta_id
UNION ALL SELECT 'Uber Trip', c.nome, s.origem FROM financas.sugerir_conta(:'fam', 'Uber Trip', 20) s JOIN financas.contas c ON c.id = s.conta_id;

\echo '── Regra retroativa: reclassifica histórico com log'
SELECT financas.aplicar_regra(:'r_eats', true) AS n_eats, financas.aplicar_regra(:'r_uber', true) AS n_uber;
SELECT l.descricao, c.nome AS categoria FROM financas.lancamentos l JOIN financas.partidas p ON p.lancamento_id = l.id
  JOIN financas.contas c ON c.id = p.conta_id WHERE l.familia_id = :'fam' AND c.subtipo = 'resultado' ORDER BY l.numero;

\echo '── Aprendizado: "PADARIA PAO QUENTE" lançada 4x em Mercado; 2 corrigidas em massa para Padaria e açougue'
SELECT financas.lancar_rapido(:'fam', 12, :'merc', :'cc', 'PADARIA PAO QUENTE', '2026-12-01');
SELECT financas.lancar_rapido(:'fam', 15, :'merc', :'cc', 'PADARIA PAO QUENTE', '2026-12-02');
SELECT financas.lancar_rapido(:'fam', 18, :'merc', :'cc', 'PADARIA PAO QUENTE', '2026-12-03') AS l_pad \gset
SELECT financas.lancar_rapido(:'fam', 21, :'merc', :'cc', 'PADARIA PAO QUENTE', '2026-12-04') AS l_pad2 \gset
\echo '   edição em massa: 2 lançamentos → Padaria e açougue'
SELECT id AS padac FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.02.1.03' \gset
SELECT financas.reclassificar_lancamentos(ARRAY[:'l_pad', :'l_pad2']::uuid[], :'padac', 'Padaria não é mercado') AS n_massa;
SELECT c.nome, s.origem, s.confianca FROM financas.sugerir_conta(:'fam', 'Padaria Pão Quente 05/12', 9) s JOIN financas.contas c ON c.id = s.conta_id;

\echo '── Importação CSV (sem FITID): 4 linhas, 1 duplicata interna legítima (2 cafés iguais no mesmo dia)'
SELECT financas.importar_extrato(:'fam', :'cc', 'csv', 'extrato_dez.csv', '[
  {"data":"2026-12-10","valor":-9.5,"descricao":"CAFE DO PONTO"},
  {"data":"2026-12-10","valor":-9.5,"descricao":"CAFE DO PONTO"},
  {"data":"2026-12-11","valor":-35.0,"descricao":"Uber *Trip 11/12"},
  {"data":"2026-12-05","valor":15000,"descricao":"SALARIO EMPRESA X"}]'::jsonb) AS imp1 \gset
SELECT ii.data, ii.valor, ii.descricao, ii.status, c.nome AS sugestao, ii.origem_sugestao
  FROM financas.importacao_itens ii LEFT JOIN financas.contas c ON c.id = ii.conta_sugerida_id WHERE importacao_id = :'imp1' ORDER BY data, valor;
SELECT id AS item_sal FROM financas.importacao_itens WHERE importacao_id = :'imp1' AND valor = 15000 \gset
SELECT financas.confirmar_importacao(:'imp1', jsonb_build_array(jsonb_build_object('id', :'item_sal', 'conta_id', :'sal'))) AS confirmados;

\echo '── Reimportar o MESMO arquivo → tudo duplicado'
SELECT financas.importar_extrato(:'fam', :'cc', 'csv', 'extrato_dez.csv', '[
  {"data":"2026-12-10","valor":-9.5,"descricao":"CAFE DO PONTO"},
  {"data":"2026-12-10","valor":-9.5,"descricao":"CAFE DO PONTO"},
  {"data":"2026-12-11","valor":-35.0,"descricao":"Uber *Trip 11/12"},
  {"data":"2026-12-05","valor":15000,"descricao":"SALARIO EMPRESA X"}]'::jsonb) AS imp2 \gset
SELECT total, novas, duplicadas FROM financas.importacoes WHERE id = :'imp2';

\echo '── OFX do cartão (FITID) + pagamento de fatura no extrato bancário'
SELECT financas.importar_extrato(:'fam', :'kc', 'ofx', 'nubank.ofx', '[
  {"data":"2026-12-01","valor":-120.0,"descricao":"Netflix.com","fitid":"NU-001"},
  {"data":"2026-12-02","valor":-45.0,"descricao":"UBER *EATS","fitid":"NU-002"},
  {"data":"2026-12-02","valor":20.0,"descricao":"Estorno UBER *EATS","fitid":"NU-003"}]'::jsonb) AS imp3 \gset
SELECT id AS it_net FROM financas.importacao_itens WHERE importacao_id = :'imp3' AND descricao = 'Netflix.com' \gset
SELECT financas.confirmar_importacao(:'imp3', jsonb_build_array(jsonb_build_object('id', :'it_net', 'conta_id', :'strm')));
SELECT id AS fat_dez FROM financas.faturas WHERE cartao_id = :'k' AND referencia = '2026-12-01' \gset
SELECT total_fatura AS tot_fat FROM financas.v_faturas WHERE id = :'fat_dez' \gset
SELECT financas.importar_extrato(:'fam', :'cc', 'ofx', 'itau.ofx',
  jsonb_build_array(jsonb_build_object('data','2026-12-10','valor', -(:tot_fat)::numeric,'descricao','PAGTO FATURA NUBANK','fitid','IT-777'))) AS imp4 \gset
SELECT id AS it_pag FROM financas.importacao_itens WHERE importacao_id = :'imp4' \gset
SELECT financas.confirmar_importacao(:'imp4', jsonb_build_array(jsonb_build_object('id', :'it_pag', 'conta_id', :'kc')));

\set ON_ERROR_STOP 0
\echo '── Arquivo inválido (data impossível) → lote inteiro rejeitado com a linha do erro'
SELECT financas.importar_extrato(:'fam', :'cc', 'csv', 'ruim.csv', '[{"data":"2026-12-01","valor":-1,"descricao":"ok"},{"data":"2026-13-45","valor":-1,"descricao":"ruim"}]');
\echo '── Valor zero → rejeitado'
SELECT financas.importar_extrato(:'fam', :'cc', 'csv', 'zero.csv', '[{"data":"2026-12-01","valor":0,"descricao":"zero"}]');
\set ON_ERROR_STOP 1

CREATE TEMP TABLE _x AS SELECT :'fam'::uuid fam, :'imp1'::uuid imp1, :'imp2'::uuid imp2, :'fat_dez'::uuid fat_dez, :'kc'::uuid kc, :'l_pad'::uuid l_pad;
DO $$
DECLARE x _x; v numeric; n int; s record;
BEGIN
  SELECT * INTO x FROM _x;
  SELECT c.codigo INTO s FROM financas.sugerir_conta(x.fam, 'UBER *EATS 123', 40) g JOIN financas.contas c ON c.id = g.conta_id;
  ASSERT s.codigo = '5.02.2.02', 'prioridade: Uber Eats deveria ir para Delivery';
  RAISE NOTICE '✔ regras avaliadas por prioridade (Uber Eats → Delivery antes de Uber → Aplicativos)';
  SELECT count(*) INTO n FROM financas.reclassificacoes WHERE familia_id = x.fam AND origem LIKE 'regra:%';
  ASSERT n = 3, format('retroativa deveria reclassificar 3, fez %s', n);
  RAISE NOTICE '✔ aplicação retroativa opcional reclassificou 3 lançamentos com log (origem = regra)';
  SELECT * INTO s FROM financas.sugerir_conta(x.fam, 'Padaria Pão Quente 05/12', 9);
  ASSERT (SELECT codigo FROM financas.contas WHERE id = s.conta_id) = '5.02.1.03' AND s.origem = 'historico',
    'aprendizado deveria sugerir Padaria (correções pesam 3×)';
  ASSERT (SELECT count(*) FROM financas.reclassificacoes WHERE origem = 'massa' AND familia_id = x.fam) = 2, 'log da edição em massa';
  RAISE NOTICE '✔ edição em massa com log; sugestão aprendida das correções (2 corrigidos × 3 > 2 originais)';
  ASSERT (SELECT novas FROM financas.importacoes WHERE id = x.imp1) = 4, 'CSV: 4 novas (cafés iguais distintos por ordinal)';
  ASSERT (SELECT duplicadas FROM financas.importacoes WHERE id = x.imp2) = 4 AND (SELECT novas FROM financas.importacoes WHERE id = x.imp2) = 0,
    'reimportação deveria ser 100% duplicada';
  ASSERT (SELECT c.codigo FROM financas.importacao_itens ii JOIN financas.contas c ON c.id = ii.conta_sugerida_id
           WHERE ii.importacao_id = x.imp1 AND ii.valor = -35) = '5.03.2.01', 'sugestão por regra na importação';
  RAISE NOTICE '✔ importação: deduplicação por FITID/hash (reimportar = 0 novas), sugestão de categoria por regra';
  SELECT saldo_aberto INTO v FROM financas.v_faturas WHERE id = x.fat_dez;
  ASSERT v = 0, format('fatura nubank dez deveria estar quitada pelo pagamento importado (saldo %s)', v);
  ASSERT (SELECT total_fatura FROM financas.v_faturas WHERE id = x.fat_dez) = 145, 'fatura = 120 + 45 − 20';
  RAISE NOTICE '✔ OFX de cartão: compras, estorno como crédito na fatura (145,00) e pagamento no extrato quitou a fatura';
  ASSERT (SELECT count(*) FROM financas.importacoes WHERE familia_id = x.fam) = 4, 'importações inválidas não deveriam persistir';
  RAISE NOTICE '✔ arquivo inválido/valor zero rejeitados sem gravar nada';
  ASSERT (SELECT valor FROM financas.balanco(x.fam, '2026-12-31') WHERE codigo = 'T.CHK') = 0, 'balanço fecha';
END $$;
RESET ROLE;
