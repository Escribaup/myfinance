-- 0024 · Tela Investimentos × CDI: posição diária sem lançamento, rendimento mensal, % do CDI com aportes e resgates
\set QUIET on
SET financas.hoje = '2027-01-03';
SET ROLE service_role;
SELECT financas.upsert_cdi((SELECT jsonb_agg(jsonb_build_object('data', to_char(d,'DD/MM/YYYY'), 'valor', '0,050000'))
  FROM generate_series('2026-11-02'::date, '2026-12-31'::date, '1 day') d
 WHERE extract(isodow FROM d) < 6 AND d NOT IN ('2026-11-02','2026-11-20','2026-12-25'))) \gset x_
RESET ROLE;
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
SELECT financas.criar_familia('Família tela investimentos') AS fam \gset
SELECT financas.conta_codigo(:'fam','1.1.1.01') AS cc \gset
SELECT financas.registrar(jsonb_build_object('familia_id', :'fam', 'tipo','abertura','data_competencia','2026-10-31','descricao','Abertura',
  'partidas', jsonb_build_array(jsonb_build_object('conta_id', :'cc','debito',100000), jsonb_build_object('conta_id', financas.conta_codigo(:'fam','3.1.1.01'),'credito',100000)))) \gset x_
SELECT financas.criar_ativo(:'fam','Cofrinhos','cdb',true,'2026-11-03',50000,:'cc') AS cof \gset
SELECT financas.criar_ativo(:'fam','CDB 110','cdb',false,'2026-12-01',10000,:'cc','cdi',110) AS cdb \gset
SELECT financas.criar_ativo(:'fam','Cripto','outro',false,'2026-12-01',300,:'cc','outro',NULL) AS cri \gset
-- resgate e aporte no meio do caminho + rendimento antigo com tipo 'normal'
SELECT financas.resgatar(:'cof','2026-11-16',30000,0,0,:'cc') \gset x_
SELECT financas.aplicar(:'cof','2026-12-07',5000,:'cc') \gset x_
SELECT financas.registrar(jsonb_build_object('familia_id', :'fam','data_competencia','2026-11-30','descricao','Rendimento nov','partidas', jsonb_build_array(
  jsonb_build_object('conta_id',(SELECT conta_id FROM financas.ativos WHERE id=:'cof'),'debito',
    round(50000*financas.cdi_fator('2026-11-03','2026-11-30') - 30000*financas.cdi_fator('2026-11-16','2026-11-30') - 20000,2)),
  jsonb_build_object('conta_id',financas.conta_codigo(:'fam','4.02.1.01'),'credito',
    round(50000*financas.cdi_fator('2026-11-03','2026-11-30') - 30000*financas.cdi_fator('2026-11-16','2026-11-30') - 20000,2))))) \gset x_
\set ON_ERROR_STOP 0
\echo '── usuário comum gravando posição ou rendimento → deve falhar'
SELECT * FROM financas.registrar_posicoes(:'fam','belvo','2026-12-30','[]');
SELECT * FROM financas.lancar_rendimentos(:'fam','2026-12-01');
\set ON_ERROR_STOP 1
RESET ROLE;
UPDATE financas.ativos SET grupo_externo='itau:CDB' WHERE id=:'cof';
UPDATE financas.ativos SET acompanha_cdi=false WHERE id=:'cri';
INSERT INTO financas.ativos_externos (familia_id,fonte,id_externo,ativo_id) VALUES (:'fam','belvo','cdb1',:'cdb');
CREATE TEMP TABLE _t AS SELECT :'fam'::uuid fam, :'cof'::uuid cof, :'cdb'::uuid cdb, :'cri'::uuid cri;
GRANT SELECT ON _t TO service_role, authenticated;
SET ROLE service_role;
DO $$
DECLARE t _t; r record; n int; v numeric; v2 numeric; b numeric; j jsonb;
BEGIN
  SELECT * INTO t FROM _t;
  v := round(50000*financas.cdi_fator('2026-11-03','2026-12-30') - 30000*financas.cdi_fator('2026-11-16','2026-12-30') + 5000*financas.cdi_fator('2026-12-07','2026-12-30'),2);
  v2 := round(10000*financas.cdi_fator('2026-12-01','2026-12-30',110),2);
  SELECT count(*) INTO n FROM financas.lancamentos WHERE familia_id=t.fam;
  j := jsonb_build_array(
    jsonb_build_object('id','a','grupo','itau:CDB','nome','CDB','bruto',v-1000,'liquido',v-1010,'data','2026-12-30'),
    jsonb_build_object('id','b','grupo','itau:CDB','nome','CDB','bruto',1000,'liquido',999,'data','2026-12-30'),
    jsonb_build_object('id','z','grupo','itau:CDB','nome','CDB','bruto',0,'liquido',0,'data','2026-12-30'),
    jsonb_build_object('id','velho','grupo','itau:CDB','nome','CDB','bruto',3000,'liquido',2990,'data','2026-06-12'),
    jsonb_build_object('id','cdb1','grupo','nubank:CDB','nome','CDB','bruto',v2,'liquido',v2-20,'data','2026-12-30'),
    jsonb_build_object('id','novo','grupo','xp:FUND','nome','Fundo','bruto',1600,'liquido',1598,'data','2026-12-30'));
  CREATE TEMP TABLE _r AS SELECT * FROM financas.registrar_posicoes(t.fam,'belvo','2026-12-30',j);
  ASSERT (SELECT count(*) FROM _r WHERE situacao='gravado')=2 AND (SELECT valor FROM _r WHERE situacao='ignorado_antigo')=3000
     AND (SELECT valor FROM _r WHERE situacao='sem_cadastro')=1600, 'situações';
  ASSERT (SELECT valor_bruto FROM financas.posicoes WHERE ativo_id=t.cof)=v AND (SELECT valor_liquido FROM financas.posicoes WHERE ativo_id=t.cof)=v-11, 'soma dos papéis';
  ASSERT (SELECT count(*) FROM financas.lancamentos WHERE familia_id=t.fam)=n, 'posição não pode lançar';
  RAISE NOTICE '✔ posição diária: soma papéis, ignora saldo parado, avisa sem cadastro e não lança nada';

  -- lista cortada não vira perda
  SELECT * INTO r FROM financas.registrar_posicoes(t.fam,'belvo','2026-12-31', j - 1) WHERE ativo='Cofrinhos';
  ASSERT r.situacao='incompleto' AND NOT EXISTS (SELECT 1 FROM financas.posicoes WHERE ativo_id=t.cof AND data='2026-12-31'), 'incompleto';
  SELECT * INTO r FROM financas.registrar_posicoes(t.fam,'belvo','2027-01-20', j) WHERE ativo='Cofrinhos';
  ASSERT r.situacao='desatualizado', 'desatualizado';
  ASSERT (SELECT count(*) FROM financas.posicoes WHERE ativo_id=t.cof)=1, 'nada gravado nos dois casos';
  RAISE NOTICE '✔ lista incompleta ou banco parado: não grava posição (sem perda falsa)';

  SELECT * INTO r FROM financas.investimentos_tela(t.fam,'2026-12-31') WHERE ativo_id=t.cof AND periodo='inicio';
  ASSERT abs(r.pct_cdi-100)<0.05, format('Cofrinhos com aporte e resgate: %s', r.pct_cdi);
  ASSERT r.valor_bruto=v AND r.impostos=11 AND r.valor_liquido=v-11 AND r.sem_cadastro=1 AND r.fim='2026-12-30', 'valores da tela';
  SELECT * INTO r FROM financas.investimentos_tela(t.fam,'2026-12-31') WHERE ativo_id=t.cof AND periodo='mes';
  ASSERT abs(r.pct_cdi-100)<0.1 AND r.inicio='2026-11-30', format('mês: %s', r.pct_cdi);
  SELECT * INTO r FROM financas.investimentos_tela(t.fam,'2026-12-31') WHERE ativo_id=t.cdb AND periodo='inicio';
  ASSERT abs(r.pct_cdi-110)<0.2, format('CDB: %s', r.pct_cdi);
  SELECT * INTO r FROM financas.investimentos_tela(t.fam,'2026-12-31') WHERE ativo_id=t.cri AND periodo='inicio';
  ASSERT r.valor_bruto=300 AND r.pct_cdi IS NULL AND r.ganho IS NULL, 'cripto sem comparação';
  SELECT * INTO r FROM financas.investimentos_tela(t.fam,'2026-12-31') WHERE ativo_id IS NULL AND periodo='inicio';
  ASSERT r.valor_bruto=v+v2 AND r.pct_cdi BETWEEN 100 AND 110, 'carteira';
  RAISE NOTICE '✔ %% do CDI exato com aporte e resgate (100 e 110); cripto à parte; carteira entre os dois';

  ASSERT (SELECT ganho FROM financas.investimentos_serie(t.fam,'2026-10-31','2026-12-31') WHERE data='2026-12-31')=r.ganho, 'série = tela';
  ASSERT (SELECT abs(ganho-ganho_cdi)<0.02 FROM financas.investimentos_serie(t.fam,'2026-10-31','2026-12-31') WHERE data='2026-11-30'), 'série nov';
  RAISE NOTICE '✔ gráfico bate com a tela';

  b := r.ganho;
  CREATE TEMP TABLE _l AS SELECT * FROM financas.lancar_rendimentos(t.fam,'2026-12-01');
  RESET ROLE;  -- service_role não lê os relatórios
  ASSERT (SELECT count(*) FROM _l WHERE situacao='lancado')=2, 'lançamentos do mês';
  ASSERT (SELECT saldo FROM financas.saldos(t.fam,'2026-12-31') s JOIN financas.ativos a ON a.conta_id=s.conta_id WHERE a.id=t.cof)=v, 'saldo contábil = banco';
  ASSERT NOT EXISTS (SELECT 1 FROM financas.lancar_rendimentos(t.fam,'2026-12-01')), 'repetir não duplica';
  ASSERT (SELECT valor FROM financas.balanco(t.fam,'2026-12-31') WHERE codigo='T.CHK')=0, 'balanço';
  ASSERT (SELECT ganho FROM financas.investimentos_tela(t.fam,'2026-12-31') WHERE ativo_id IS NULL AND periodo='inicio')=b, 'lançar não muda a tela';
  RAISE NOTICE '✔ um rendimento por mês; saldo igual ao banco; repetir não duplica; balanço fecha';

  PERFORM * FROM financas.registrar_posicoes(t.fam,'manual','2026-11-30', jsonb_build_array(jsonb_build_object('id','x','grupo','itau:CDB','nome','CDB','bruto',25000,'data','2026-11-30')));
  SELECT * INTO r FROM financas.lancar_rendimentos(t.fam,'2026-11-01');
  ASSERT r.situacao='conferir' AND r.lancamento_id IS NULL, 'variação anormal não lança';
  BEGIN PERFORM * FROM financas.lancar_rendimentos(t.fam,'2027-01-01'); ASSERT false, 'mês aberto'; EXCEPTION WHEN raise_exception THEN NULL; END;
  RAISE NOTICE '✔ variação acima de 5%% fica para conferir; mês em aberto é recusado';
END $$;
RESET ROLE;
-- 0025: fim do período acompanha a última taxa do CDI; mês sem valor inicial conhecido fica vazio
DO $$
DECLARE t record; r record; a uuid; k date;
BEGIN
  SELECT * INTO t FROM _t;
  PERFORM set_config('financas.rpc','on',true);
  a := financas.criar_ativo(t.fam,'CDB sem valor em novembro','cdb',false,'2026-11-03',0,NULL,'cdi',100);
  PERFORM financas.registrar(jsonb_build_object('familia_id',t.fam,'tipo','investimento','data_competencia','2026-11-03','descricao','x','partidas',jsonb_build_array(
    jsonb_build_object('conta_id',(SELECT conta_id FROM financas.ativos WHERE id=a),'debito',10000),
    jsonb_build_object('conta_id',financas.conta_codigo(t.fam,'3.1.1.01'),'credito',10000))));
  INSERT INTO financas.posicoes (familia_id,ativo_id,data,valor_bruto) SELECT t.fam,a,d,round(10000*financas.cdi_fator('2026-11-03',d),2) FROM unnest(ARRAY['2026-12-23','2026-12-28']::date[]) d;
  ASSERT NOT EXISTS (SELECT 1 FROM financas._desempenho_ativo(a,'2026-11-30','2026-12-31')), 'mês sem valor inicial';
  SELECT * INTO r FROM financas._desempenho_ativo(a,'1900-01-01','2026-12-31');
  ASSERT r.fim='2026-12-28' AND abs(r.ganho/r.ganho_cdi-1)<0.0005, 'desde o início';
  DELETE FROM financas.cdi_diario WHERE data >= '2026-12-24';  -- taxa ainda não publicada
  SELECT * INTO r FROM financas._desempenho_ativo(a,'1900-01-01','2026-12-31');
  ASSERT r.fim='2026-12-23' AND abs(r.ganho/r.ganho_cdi-1)<0.0005, format('fim %s', r.fim);
  RAISE NOTICE '✔ CDI atrasado não infla o percentual; mês sem valor inicial fica vazio';
  RAISE EXCEPTION 'desfaz' USING ERRCODE='P0099';
EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL;
END $$;
-- outro usuário não vê nada
SET ROLE authenticated; SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000b';
DO $$ BEGIN ASSERT NOT EXISTS (SELECT 1 FROM financas.investimentos_tela((SELECT fam FROM _t),'2026-12-31') WHERE valor_bruto IS NOT NULL), 'RLS';
  RAISE NOTICE '✔ outra família não enxerga os investimentos'; END $$;
RESET ROLE;
