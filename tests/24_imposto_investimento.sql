-- 0027 · Imposto por investimento. Os valores de banco são o formato real do Itaú/Nubank (centavos truncados).
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
SELECT financas.criar_familia('Família imposto') AS fam \gset
SELECT financas.criar_ativo(:'fam','Cofrinhos','cdb',true,'2026-10-16',0,NULL) AS cdb \gset
SELECT financas.criar_ativo(:'fam','Caixinha','rdb',false,'2026-12-17',0,NULL) AS rdb \gset
SELECT financas.criar_ativo(:'fam','LCA','lca',false,'2026-11-18',0,NULL,'pre',11,'isento') AS lca \gset
SELECT financas.criar_ativo(:'fam','Tesouro','tesouro',false,'2024-10-25',0,NULL) AS tes \gset
SELECT financas.criar_ativo(:'fam','Fundo','fundo',false,'2026-11-18',0,NULL) AS fun \gset
RESET ROLE;
INSERT INTO financas.ativos_externos (familia_id,fonte,id_externo,ativo_id) VALUES
 (:'fam','t','c1',:'cdb'),(:'fam','t','c2',:'cdb'),(:'fam','t','r1',:'rdb'),(:'fam','t','l1',:'lca'),(:'fam','t','l2',:'lca'),(:'fam','t','t1',:'tes'),(:'fam','t','f1',:'fun');
CREATE TEMP TABLE _i AS SELECT :'fam'::uuid fam; GRANT SELECT ON _i TO authenticated, service_role;
SET ROLE service_role;
DO $$
DECLARE f uuid; r record; j jsonb; n int;
BEGIN
  SELECT fam INTO f FROM _i;
  j := '[{"id":"c1","nome":"c1","bruto":102675.40,"liquido":102073.44,"data":"2027-01-01","compra":"2026-10-16","emissao":"2026-10-16","vencimento":"2031-09-22","aplicado":100000},
   {"id":"c2","nome":"c2","bruto":990,"liquido":990,"data":"2027-01-01","compra":"2026-10-16","vencimento":"2027-04-10","aplicado":1000},
   {"id":"r1","nome":"r1","bruto":3015.73,"liquido":3006.10,"data":"2027-01-01","compra":"2026-12-17","emissao":"2026-12-17","vencimento":"2027-12-17","aplicado":3000},
   {"id":"l1","nome":"l1","bruto":506.16,"liquido":506.16,"data":"2026-12-31","compra":"2026-11-18","emissao":"2026-11-18","vencimento":"2028-11-17","aplicado":500},
   {"id":"l2","nome":"l2","bruto":110,"liquido":100,"data":"2027-01-01","compra":"2027-01-01","emissao":"2027-01-01","vencimento":"2029-01-01","aplicado":100},
   {"id":"t1","nome":"t1","bruto":380.60,"liquido":368.96,"data":"2026-12-31","compra":"2024-10-25","vencimento":"2032-12-15","aplicado":302.944},
   {"id":"f1","nome":"f1","bruto":507.51,"liquido":505.87,"data":"2026-12-31"}]';
  SELECT count(*) INTO n FROM financas.registrar_posicoes(f,'t','2027-01-01',j) WHERE situacao='gravado';
  ASSERT n=5, n::text;
  -- reenvio sem os dados de compra não apaga
  PERFORM * FROM financas.registrar_posicoes(f,'t','2027-01-01',(SELECT jsonb_agg(x-'compra'-'emissao'-'vencimento'-'aplicado') FROM jsonb_array_elements(j) x));

  SELECT * INTO r FROM financas.impostos_aplicacoes(f,'2027-01-02') WHERE aplicacao='c1';
  ASSERT r.ganho=2675.40 AND r.ir=601.96 AND r.iof=0 AND r.imposto_banco=601.96 AND r.confere AND r.aliquota_ir=22.5, r::text;
  ASSERT r.proxima_queda='2027-04-15' AND r.proxima_aliquota=20 AND r.economia_espera=66.88 AND r.aliquota_vencimento=15 AND NOT r.isento, r::text;
  ASSERT (SELECT aliquota_ir FROM financas.impostos_aplicacoes(f,'2027-04-14') WHERE aplicacao='c1')=22.5
     AND (SELECT aliquota_ir FROM financas.impostos_aplicacoes(f,'2027-04-15') WHERE aplicacao='c1')=20, 'dia da virada';
  ASSERT (SELECT proxima_queda IS NULL AND aliquota_ir=15 FROM financas.impostos_aplicacoes(f,'2030-01-01') WHERE aplicacao='c1'), 'última faixa';
  SELECT * INTO r FROM financas.impostos_aplicacoes(f,'2027-01-02') WHERE aplicacao='c2';
  ASSERT r.ganho=-10 AND r.imposto=0 AND r.proxima_queda IS NULL, 'perda não paga; vence antes da próxima faixa';
  -- IOF: 15 dias = 50%; confere na data da posição, mostra a alíquota de hoje
  SELECT * INTO r FROM financas.impostos_aplicacoes(f,'2027-01-01') WHERE aplicacao='r1';
  ASSERT r.aliquota_iof=50 AND r.iof=7.86 AND r.ir=1.77 AND r.imposto=9.63 AND r.confere AND r.iof_zera_em='2027-01-16', r::text;
  SELECT * INTO r FROM financas.impostos_aplicacoes(f,'2027-01-16') WHERE aplicacao='r1';
  ASSERT r.iof=0 AND r.iof_zera_em IS NULL AND r.confere, r::text;
  SELECT * INTO r FROM financas.impostos_aplicacoes(f,'2027-01-02') WHERE aplicacao='l1';
  ASSERT r.isento AND r.imposto=0 AND r.confere AND r.proxima_queda IS NULL AND r.aliquota_vencimento=0, r::text;
  SELECT * INTO r FROM financas.impostos_aplicacoes(f,'2027-01-02') WHERE aplicacao='l2';
  ASSERT NOT r.isento AND r.aliquota_ir=5 AND r.ir=0.50 AND NOT r.confere AND r.proxima_queda IS NULL, 'LCA de 2027 a 5% e divergência do banco';
  SELECT * INTO r FROM financas.impostos_aplicacoes(f,'2027-01-02') WHERE aplicacao='t1';
  ASSERT r.aliquota_ir=15 AND r.ir=11.64 AND r.confere, r::text;
  SELECT * INTO r FROM financas.impostos_aplicacoes(f,'2027-01-02') WHERE aplicacao='f1';
  ASSERT r.situacao='so_banco' AND r.imposto IS NULL AND r.imposto_banco=1.64, r::text;
  ASSERT (SELECT count(*) FROM financas.impostos_aplicacoes(f,'2027-01-02'))=7;
  ASSERT NOT EXISTS (SELECT 1 FROM financas.lancamentos WHERE familia_id=f), 'não lança';
  RAISE NOTICE '✔ imposto por aplicação: faixas, IOF, isenção, perda, conferência com o banco';
END $$;
RESET ROLE;
UPDATE financas.ativos_externos SET data_compra=NULL, valor_compra=NULL WHERE id_externo='c1' AND familia_id=(SELECT fam FROM _i);
SET ROLE authenticated;
DO $$ BEGIN
  ASSERT (SELECT situacao='sem_dados_compra' AND imposto IS NULL AND imposto_banco=601.96 FROM financas.impostos_aplicacoes((SELECT fam FROM _i),'2027-01-02') WHERE aplicacao='c1'), 'sem dados';
END $$;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000b';
DO $$ BEGIN ASSERT NOT EXISTS (SELECT 1 FROM financas.impostos_aplicacoes((SELECT fam FROM _i),'2027-01-02')), 'RLS';
  RAISE NOTICE '✔ outra família não enxerga; aplicação sem data de compra fica sem cálculo'; END $$;
RESET ROLE;
SET ROLE anon;
DO $$ BEGIN PERFORM * FROM financas.impostos_aplicacoes(gen_random_uuid()); RAISE EXCEPTION 'anon executou';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
RESET ROLE;
