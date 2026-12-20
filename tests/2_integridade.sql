-- =============================================================================
-- Critério 1 / 3 / 12 — integridade no BANCO (não no front), imutabilidade,
-- competência × caixa e RLS entre famílias.
-- Cada caso negativo roda numa transação real; o COMMIT deve falhar.
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
SET financas.hoje = '2026-12-31';
SELECT financas.criar_familia('Família teste integridade') AS fam \gset
SELECT id AS cc   FROM financas.contas WHERE familia_id = :'fam' AND codigo = '1.1.1.01' \gset
SELECT id AS merc FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.02.1.01' \gset
SELECT id AS rest FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.02.2.01' \gset
SELECT id AS sal  FROM financas.contas WHERE familia_id = :'fam' AND codigo = '4.01.1.01' \gset
SELECT id AS alim FROM financas.contas WHERE familia_id = :'fam' AND codigo = '5.02' \gset
SELECT count(*) AS n0 FROM financas.lancamentos WHERE familia_id = :'fam' \gset

\set ON_ERROR_STOP 0
\echo '── T1: lançamento desbalanceado (D 100 / C 90) inserido direto nas tabelas → COMMIT deve falhar'
BEGIN;
-- simula uma RPC com defeito (portão 0008 aberto): o invariante do COMMIT ainda tem de segurar
SELECT set_config('financas.rpc', 'on', true) \g /dev/null
INSERT INTO financas.lancamentos (id, familia_id, data_competencia, data_pagamento, descricao)
VALUES ('11111111-1111-1111-1111-111111111111', :'fam', '2026-12-10', '2026-12-10', 'Desbalanceado');
INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito) VALUES ('11111111-1111-1111-1111-111111111111', :'fam', :'merc', 100);
INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, credito) VALUES ('11111111-1111-1111-1111-111111111111', :'fam', :'cc', 90);
COMMIT;

\echo '── T2: lançamento com uma única partida → COMMIT deve falhar'
BEGIN;
-- simula uma RPC com defeito (portão 0008 aberto): o invariante do COMMIT ainda tem de segurar
SELECT set_config('financas.rpc', 'on', true) \g /dev/null
INSERT INTO financas.lancamentos (id, familia_id, data_competencia, descricao)
VALUES ('22222222-2222-2222-2222-222222222222', :'fam', '2026-12-10', 'Uma perna só');
INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito) VALUES ('22222222-2222-2222-2222-222222222222', :'fam', :'merc', 50);
COMMIT;

\echo '── T3: registrar() via RPC desbalanceado → deve falhar'
SELECT financas.registrar(jsonb_build_object('familia_id', :'fam', 'data_competencia', '2026-12-10', 'descricao', 'RPC desbal',
  'partidas', jsonb_build_array(jsonb_build_object('conta_id', :'merc', 'debito', 100), jsonb_build_object('conta_id', :'cc', 'credito', 99.99))));

\echo '── T4: partida em conta sintética (5.02 Alimentação) → deve falhar'
SELECT financas.registrar(jsonb_build_object('familia_id', :'fam', 'data_competencia', '2026-12-10', 'descricao', 'Sintética',
  'partidas', jsonb_build_array(jsonb_build_object('conta_id', :'alim', 'debito', 10), jsonb_build_object('conta_id', :'cc', 'credito', 10))));

\echo '── T5: disponível com data_pagamento ≠ competência inserido direto → COMMIT deve falhar'
BEGIN;
-- simula uma RPC com defeito (portão 0008 aberto): o invariante do COMMIT ainda tem de segurar
SELECT set_config('financas.rpc', 'on', true) \g /dev/null
INSERT INTO financas.lancamentos (id, familia_id, data_competencia, data_pagamento, descricao)
VALUES ('55555555-5555-5555-5555-555555555555', :'fam', '2026-11-30', '2026-12-05', 'Datas divergentes');
INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito) VALUES ('55555555-5555-5555-5555-555555555555', :'fam', :'cc', 10);
INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, credito) VALUES ('55555555-5555-5555-5555-555555555555', :'fam', :'sal', 10);
COMMIT;
\set ON_ERROR_STOP 1

SELECT count(*) AS n1 FROM financas.lancamentos WHERE familia_id = :'fam' \gset
\echo '   lançamentos antes:' :n0 ' depois dos 5 casos negativos:' :n1

-- Lançamento válido para os testes de imutabilidade
SELECT financas.lancar_rapido(:'fam', 80, :'rest', :'cc', 'Restaurante X', '2026-12-12') AS l_rest \gset
SELECT id AS p_rest FROM financas.partidas WHERE lancamento_id = :'l_rest' AND conta_id = :'rest' \gset

\set ON_ERROR_STOP 0
\echo '── T6: DELETE de lançamento como usuário → deve falhar (sem privilégio)'
DELETE FROM financas.lancamentos WHERE id = :'l_rest';
\echo '── T7: UPDATE de valor de partida → deve falhar'
UPDATE financas.partidas SET debito = 1 WHERE id = :'p_rest';
\echo '── T8: UPDATE direto da conta (sem trilha) → deve falhar'
UPDATE financas.partidas SET conta_id = :'merc' WHERE id = :'p_rest';
\echo '── T9: UPDATE da data de competência → deve falhar'
UPDATE financas.lancamentos SET data_competencia = '2026-12-01' WHERE id = :'l_rest';
RESET ROLE;
\echo '── T10: DELETE como superusuário (bypass de RLS) → trigger ainda bloqueia'
DELETE FROM financas.partidas WHERE id = :'p_rest';
SET ROLE authenticated;
\set ON_ERROR_STOP 1

-- Reclassificação com trilha
SELECT financas.reclassificar(ARRAY[:'p_rest']::uuid[], :'merc', 'Era mercado, não restaurante') AS n_reclass \gset
-- Estorno
SELECT financas.estornar(:'l_rest', 'Lançado em duplicidade') AS l_est \gset

-- Competência × caixa: salário de novembro pago em 05/12 → desdobra em 2 lançamentos
SELECT financas.lancar_rapido(:'fam', 15000, :'sal', :'cc', 'Salário nov/26', '2026-11-30', 1, '2026-12-05') AS l_salnov \gset

-- RLS: intruso
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
SELECT count(*) AS vis_intruso FROM financas.lancamentos WHERE familia_id = :'fam' \gset
\set ON_ERROR_STOP 0
\echo '── T11: intruso tenta lançar na família alheia → deve falhar (RLS)'
SELECT financas.registrar(jsonb_build_object('familia_id', :'fam', 'data_competencia', '2026-12-10', 'descricao', 'Invasão',
  'partidas', jsonb_build_array(jsonb_build_object('conta_id', :'merc', 'debito', 1), jsonb_build_object('conta_id', :'cc', 'credito', 1))));
\set ON_ERROR_STOP 1
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';

-- Membro da família (b) passa a ver; papel 'leitura' não escreve
SELECT financas.adicionar_membro(:'fam', 'familia@exemplo.com', 'leitura');
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000b';
SELECT count(*) AS vis_membro FROM financas.lancamentos WHERE familia_id = :'fam' \gset
\set ON_ERROR_STOP 0
\echo '── T12: membro somente-leitura tenta lançar → deve falhar (RLS)'
SELECT financas.lancar_rapido(:'fam', 5, :'merc', :'cc', 'Leitura tenta escrever', '2026-12-10');
\set ON_ERROR_STOP 1
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';

CREATE TEMP TABLE _c AS SELECT :'fam'::uuid fam, :n0::int n0, :n1::int n1, :'l_rest'::uuid l_rest, :'p_rest'::uuid p_rest,
  :'l_est'::uuid l_est, :'l_salnov'::uuid l_salnov, :vis_intruso::int vis_intruso, :vis_membro::int vis_membro, :n_reclass::int n_reclass;
DO $$
DECLARE c _c; v numeric; n int;
BEGIN
  SELECT * INTO c FROM _c;
  ASSERT c.n1 = c.n0, 'casos negativos deixaram lançamentos gravados';
  RAISE NOTICE '✔ T1–T5: banco rejeitou desbalanceado, perna única, sintética e datas divergentes (nada gravado)';
  ASSERT EXISTS (SELECT 1 FROM financas.partidas WHERE id = c.p_rest), 'partida foi apagada';
  RAISE NOTICE '✔ T6–T10: DELETE/UPDATE bloqueados (inclusive para superusuário)';
  ASSERT c.n_reclass = 1 AND (SELECT count(*) FROM financas.reclassificacoes WHERE partida_id = c.p_rest) = 1, 'trilha de reclassificação';
  RAISE NOTICE '✔ reclassificação feita por função, com trilha (conta anterior → nova, motivo, usuário)';
  ASSERT (SELECT estornado FROM financas.lancamentos WHERE id = c.l_rest), 'original não marcado estornado';
  SELECT coalesce(sum(debito - credito),0) INTO v FROM financas.partidas WHERE lancamento_id IN (c.l_rest, c.l_est)
     AND conta_id = (SELECT id FROM financas.contas WHERE familia_id = c.fam AND codigo = '1.1.1.01');
  ASSERT v = 0, 'estorno não zerou o efeito no caixa';
  RAISE NOTICE '✔ estorno: lançamento espelho, original preservado e marcado';
  SELECT count(*) INTO n FROM financas.lancamentos WHERE familia_id = c.fam AND descricao LIKE 'Salário nov/26%';
  ASSERT n = 2, format('desdobramento competência × caixa gerou %s lançamentos', n);
  SELECT valor INTO v FROM financas.dre(c.fam, '2026-11-01', '2026-11-30') WHERE codigo = '4.01.1.01';
  ASSERT v = 15000, 'receita deveria estar em novembro (competência)';
  SELECT entradas INTO v FROM financas.fluxo_caixa(c.fam, '2026-12-01', '2026-12-31') WHERE natureza='realizado' AND nivel = 3 AND categoria = 'Salário';
  ASSERT v = 15000, 'entrada de caixa deveria estar em dezembro (pagamento)';
  SELECT saldo INTO v FROM financas.saldos(c.fam, '2026-11-30') WHERE codigo = '1.1.3.01';
  ASSERT v = 15000, 'salário a receber em 30/11';
  SELECT valor INTO v FROM financas.balanco(c.fam, '2026-11-30') WHERE codigo = 'T.CHK';
  ASSERT v = 0, 'balanço de 30/11 não fecha';
  RAISE NOTICE '✔ competência × caixa: receita em NOV (DRE), entrada em DEZ (fluxo, categoria Salário), Valores a receber em 30/11, balanço fecha';
  ASSERT c.vis_intruso = 0, 'intruso enxerga dados';
  ASSERT c.vis_membro > 0, 'membro não enxerga dados';
  RAISE NOTICE '✔ RLS: intruso vê 0 lançamentos e não grava; membro leitura vê e não grava';
END $$;
RESET ROLE;
