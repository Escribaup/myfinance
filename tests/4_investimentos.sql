-- =============================================================================
-- Critério 9 — Investimentos × CDI: % do CDI por período, IR regressivo, IOF.
-- CDI sintético com taxa constante (0,05% a.d.) para conferência analítica:
--   fator dez/26 = 1,0005^n (n = dias úteis com taxa entre 01/12 e 30/12)
-- =============================================================================
\set QUIET on
SET financas.hoje = '2026-12-31';
-- Carga do CDI como a Edge Function faria (service_role)
SET ROLE service_role;
SELECT financas.upsert_cdi((SELECT jsonb_agg(jsonb_build_object('data', to_char(d,'DD/MM/YYYY'), 'valor', '0,050000'))
  FROM generate_series('2026-11-02'::date, '2026-12-31'::date, '1 day') d
 WHERE extract(isodow FROM d) < 6 AND d NOT IN ('2026-11-02','2026-11-20','2026-12-25'))) AS cdi_carregado \gset
RESET ROLE;

SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
\set ON_ERROR_STOP 0
\echo '── usuário comum tentando gravar CDI → deve falhar'
SELECT financas.upsert_cdi('[{"data":"01/01/2027","valor":"9"}]');
\set ON_ERROR_STOP 1

SELECT financas.criar_familia('Família teste investimentos') AS fam \gset
SELECT id AS cc  FROM financas.contas WHERE familia_id = :'fam' AND codigo = '1.1.1.01' \gset
SELECT id AS pl0 FROM financas.contas WHERE familia_id = :'fam' AND codigo = '3.1.1.01' \gset
SELECT financas.registrar(jsonb_build_object('familia_id', :'fam', 'tipo', 'abertura', 'data_competencia', '2026-11-30',
  'descricao', 'Abertura', 'partidas', jsonb_build_array(jsonb_build_object('conta_id', :'cc', 'debito', 50000),
  jsonb_build_object('conta_id', :'pl0', 'credito', 50000)))) \gset x_

SELECT financas.criar_ativo(:'fam', 'CDB Liquidez 100% CDI', 'cdb', true, '2026-12-01', 10000, :'cc', 'cdi', 100) AS a100 \gset
SELECT financas.criar_ativo(:'fam', 'CDB 110% CDI 2028', 'cdb', false, '2026-12-01', 10000, :'cc', 'cdi', 110, 'regressivo', '2028-12-01') AS a110 \gset
SELECT financas.criar_ativo(:'fam', 'LCA 95% CDI', 'lca', false, '2026-12-01', 10000, :'cc', 'cdi', 95, 'isento') AS alca \gset

-- Marcação intermediária (20/12) e em 31/12 com o valor teórico (taxa × % do CDI)
SELECT financas.marcar_posicao(:'a100', '2026-12-20', round(10000 * financas.cdi_fator('2026-12-01','2026-12-20',100), 2));
SELECT financas.marcar_posicao(:'a100', '2026-12-31', round(10000 * financas.cdi_fator('2026-12-01','2026-12-31',100), 2));
SELECT financas.marcar_posicao(:'a110', '2026-12-31', round(10000 * financas.cdi_fator('2026-12-01','2026-12-31',110), 2));
SELECT financas.marcar_posicao(:'alca', '2026-12-31', round(10000 * financas.cdi_fator('2026-12-01','2026-12-31',95), 2));

\echo '── CDI acumulado dez/26 (01/12 → 31/12)'
SELECT count(*) AS dias_uteis, round((financas.cdi_fator('2026-12-01','2026-12-31') - 1) * 100, 6) AS cdi_pct
  FROM financas.cdi_diario WHERE data >= '2026-12-01' AND data < '2026-12-31';
\echo '── Painel de investimentos em 31/12/2026'
SELECT coalesce(nome,'?') nome, periodo, valor_final, ganho, round(retorno_bruto*100,4) ret_bruto_pct,
       round(retorno_liquido*100,4) ret_liq_pct, round(cdi*100,4) cdi_pct, round(pct_cdi_bruto,2) pct_cdi_bruto, round(pct_cdi_liquido,2) pct_cdi_liq
  FROM financas.painel_investimentos(:'fam', '2026-12-31') WHERE periodo = 'inicio';
\echo '── Tributos estimados (resgate hipotético)'
SELECT 'em 20/12 (19 dias)' quando, * FROM financas.tributos_estimados(:'a100', '2026-12-20')
UNION ALL SELECT 'em 31/12 (30 dias)', * FROM financas.tributos_estimados(:'a100', '2026-12-31')
UNION ALL SELECT 'LCA 31/12 (isenta)', * FROM financas.tributos_estimados(:'alca', '2026-12-31');

-- Resgate real com IR: contabiliza D banco (líquido) + D IR / C ativo (bruto)
SELECT * FROM financas.tributos_estimados(:'a100', '2026-12-31') \gset t_
SELECT financas.resgatar(:'a100', '2026-12-31', :t_valor_bruto, :t_ir, :t_iof, :'cc') AS resg \gset

CREATE TEMP TABLE _i AS SELECT :'fam'::uuid fam, :'a100'::uuid a100, :'a110'::uuid a110, :'alca'::uuid alca, :cdi_carregado::int cdi_n;
DO $$
DECLARE i _i; r record; v numeric;
BEGIN
  SELECT * INTO i FROM _i;
  ASSERT i.cdi_n = 41, format('CDI carregado %s', i.cdi_n);
  ASSERT financas.aliquota_ir(180) = 22.5 AND financas.aliquota_ir(181) = 20 AND financas.aliquota_ir(360) = 20
     AND financas.aliquota_ir(361) = 17.5 AND financas.aliquota_ir(720) = 17.5 AND financas.aliquota_ir(721) = 15, 'faixas IR';
  ASSERT financas.aliquota_iof(1) = 96 AND financas.aliquota_iof(29) = 3 AND financas.aliquota_iof(30) = 0, 'IOF';
  RAISE NOTICE '✔ faixas: IR 22,5/20/17,5/15 nos limites 180/360/720; IOF 96%% (1 dia) → 3%% (29) → 0 (30)';

  SELECT * INTO r FROM financas.painel_investimentos(i.fam, '2026-12-31') WHERE ativo_id = i.a100 AND periodo = 'inicio';
  ASSERT abs(r.pct_cdi_bruto - 100) < 0.05, format('100%% CDI deu %s', r.pct_cdi_bruto);
  SELECT * INTO r FROM financas.painel_investimentos(i.fam, '2026-12-31') WHERE ativo_id = i.a110 AND periodo = 'inicio';
  ASSERT abs(r.pct_cdi_bruto - 110) < 0.2, format('110%% CDI deu %s', r.pct_cdi_bruto);
  ASSERT r.pct_cdi_liquido < r.pct_cdi_bruto, 'líquido deveria ser menor que bruto (IR)';
  SELECT * INTO r FROM financas.painel_investimentos(i.fam, '2026-12-31') WHERE ativo_id = i.alca AND periodo = 'inicio';
  ASSERT abs(r.pct_cdi_bruto - 95) < 0.2 AND r.pct_cdi_liquido = r.pct_cdi_bruto, 'LCA isenta: líquido = bruto';
  RAISE NOTICE '✔ %% do CDI: 100%% → ~100, 110%% → ~110 (líquido < bruto), LCA 95%% isenta (líquido = bruto)';

  SELECT * INTO r FROM financas.tributos_estimados(i.a100, '2026-12-20');
  ASSERT r.rendimento > 0, 'teste de IOF precisa de rendimento > 0';
  ASSERT r.iof = round(r.rendimento * 0.36, 2), format('IOF 19 dias: %s', r.iof);
  ASSERT r.ir = round((r.rendimento - r.rendimento * 0.36) * 0.225, 2), format('IR 19 dias: %s', r.ir);
  RAISE NOTICE '✔ resgate em 19 dias: IOF 36%% do rendimento; IR 22,5%% sobre rendimento líquido de IOF';

  ASSERT (SELECT saldo FROM financas.saldos(i.fam, '2026-12-31') s JOIN financas.ativos a ON a.conta_id = s.conta_id WHERE a.id = i.a100) = 0, 'ativo zerado após resgate';
  ASSERT (SELECT valor FROM financas.balanco(i.fam, '2026-12-31') WHERE codigo = 'T.CHK') = 0, 'balanço fecha';
  SELECT valor INTO v FROM financas.dre(i.fam, '2026-12-01', '2026-12-31') WHERE codigo = '5.09.1.03';
  ASSERT v > 0, 'IR do resgate na DRE';
  RAISE NOTICE '✔ resgate contabilizado (bruto, IR na DRE, líquido no caixa); balanço fecha';
END $$;
RESET ROLE;
