-- 0026 · Simulador "Qual vale mais a pena". Valores conferidos por cálculo independente (Python, decimal).
\set QUIET on
SET ROLE service_role;
SELECT financas.upsert_cdi('[{"data":"04/01/2027","valor":"0,050788"}]') \gset x_
RESET ROLE;
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
DO $$
DECLARE j jsonb; k jsonb; n bigint; c record; v numeric; e text;
  cdb jsonb := '{"nome":"CDB","tipo":"cdb","indexador":"cdi","taxa":100}';
  lca jsonb := '{"nome":"LCA","tipo":"lca","indexador":"cdi","taxa":88}';
BEGIN
  SELECT * INTO c FROM financas.cdi_atual_aa();
  ASSERT c.taxa_aa = 13.65, c.taxa_aa::text;
  -- emissão define a regra: 2026 isenta, 2027 a 5%
  j := financas.simular_investimentos(10000,'2026-12-31','2028-12-31', jsonb_build_array(cdb,lca));
  k := financas.simular_investimentos(10000,'2027-01-01','2029-01-01', jsonb_build_array(cdb,lca));
  ASSERT j->>'dias' = '731' AND (j->>'cdi_aa')::numeric = 13.65;
  ASSERT j->'opcoes'->0->>'nome' = 'LCA' AND (j->'opcoes'->0->>'aliquota_ir')::numeric = 0, j::text;
  ASSERT (j->'opcoes'->1->>'aliquota_ir')::numeric = 15;
  ASSERT k->'opcoes'->0->>'nome' = 'CDB' AND (k->'opcoes'->1->>'aliquota_ir')::numeric = 5, k::text;
  -- título de 2026 comprado em 2027 segue isento
  k := financas.simular_investimentos(10000,'2027-02-01','2029-02-01', jsonb_build_array(cdb,lca||'{"emissao":"2026-12-31"}'));
  ASSERT (k->'opcoes'->0->>'aliquota_ir')::numeric = 0 AND k->'opcoes'->0->>'nome' = 'LCA';
  -- taxa de empate devolvida realmente empata (cdi, pre e ipca) e o CDI limite também
  j := financas.simular_investimentos(100000,'2027-01-04','2029-01-04', jsonb_build_array(cdb,
    '{"nome":"P","tipo":"lca","indexador":"pre","taxa":11.23}'::jsonb,'{"nome":"I","tipo":"cra","indexador":"ipca","taxa":6}'::jsonb,lca), 13.65, 4);
  FOR k IN SELECT x FROM jsonb_array_elements(j->'opcoes') x WHERE (x->>'posicao')::int > 1 LOOP
    SELECT abs((y->>'rendimento_liquido')::numeric - (j->'opcoes'->0->>'rendimento_liquido')::numeric) INTO v
      FROM jsonb_array_elements(financas.simular_investimentos(100000,'2027-01-04','2029-01-04', jsonb_build_array(
        jsonb_build_object('nome','M') || ((j->'opcoes'->0) - 'nome'), k || jsonb_build_object('nome','T','taxa',k->'taxa_empate')),13.65,4)->'opcoes') y WHERE y->>'nome'='T';
    ASSERT v < 25, format('%s empata com diferença %s', k->>'nome', v);  -- 0,005 p.p. de arredondamento em 100 mil
  END LOOP;
  SELECT x INTO k FROM jsonb_array_elements(j->'opcoes') x WHERE x->>'nome'='P';
  FOREACH v IN ARRAY ARRAY[-0.02, 0.02] LOOP
    j := financas.simular_investimentos(100000,'2027-01-04','2029-01-04', jsonb_build_array(cdb,lca,
      '{"nome":"P","tipo":"lca","indexador":"pre","taxa":11.23}'::jsonb), (k->>'cdi_limite')::numeric + v);
    ASSERT (j->'opcoes'->0->>'nome' = 'P') = (v < 0), j::text;
  END LOOP;
  -- faixas do IR nas bordas e IOF: CDB e LCI cobram com 29 dias, LCA não; com 30 dias ninguém
  FOR c IN SELECT * FROM (VALUES (180,22.5),(181,20),(360,20),(361,17.5),(720,17.5),(721,15)) t(dias,aliq) LOOP
    j := financas.simular_investimentos(1000,'2027-01-01','2027-01-01'::date + c.dias, jsonb_build_array(cdb,cdb));
    ASSERT (j->'opcoes'->0->>'aliquota_ir')::numeric = c.aliq AND (j->>'empate')::boolean;
    ASSERT (j->'opcoes'->0->>'equivale_cdb_cdi')::numeric = 100 AND (j->'opcoes'->0->>'taxa_empate')::numeric = 100;
  END LOOP;
  j := financas.simular_investimentos(1000,'2027-01-01','2027-01-30', jsonb_build_array(cdb,lca,'{"tipo":"lci","indexador":"cdi","taxa":88}'::jsonb));
  FOR k IN SELECT x FROM jsonb_array_elements(j->'opcoes') x LOOP
    ASSERT (k->>'aliquota_iof')::numeric = CASE k->>'tipo' WHEN 'lca' THEN 0 ELSE 3 END; END LOOP;
  j := financas.simular_investimentos(1000,'2027-01-01','2027-01-31', jsonb_build_array(cdb,lca));
  ASSERT (j->'opcoes'->0->>'iof')::numeric + (j->'opcoes'->1->>'iof')::numeric = 0;
  -- entradas inválidas
  FOR c IN SELECT * FROM (VALUES
    (0::numeric,'2028-01-01'::date,jsonb_build_array(cdb,lca),'maior que zero'), (1000,'2027-01-01',jsonb_build_array(cdb,lca),'vencimento'),
    (1000,'2028-01-01',jsonb_build_array(cdb),'2 a 4'), (1000,'2028-01-01',jsonb_build_array(cdb,cdb||'{"tipo":"acao"}'::jsonb),'tipo de investimento'),
    (1000,'2028-01-01',jsonb_build_array(cdb,cdb||'{"indexador":"ipca","taxa":6}'),'inflação'), (1000,'2028-01-01',jsonb_build_array(cdb,cdb||'{"taxa":-1}'),'taxa inválida'),
    (1000,'2028-01-01',jsonb_build_array(cdb,cdb||'{"indexador":"x","taxa":6}'),'tipo de taxa'), (1000,'2028-01-01',jsonb_build_array(cdb,lca||'{"emissao":"2027-06-01"}'),'emissão')) t(valor,venc,ops,msg) LOOP
    e := NULL;
    BEGIN PERFORM financas.simular_investimentos(c.valor,'2027-01-01',c.venc,c.ops); EXCEPTION WHEN raise_exception THEN e := SQLERRM; END;
    ASSERT e LIKE '%'||c.msg||'%', format('esperava "%s", veio "%s"', c.msg, e);
  END LOOP;
  BEGIN UPDATE financas.regras_ir_investimento SET aliquota = 0; RAISE EXCEPTION 'usuário alterou alíquota';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RAISE NOTICE '✔ simulador: regra de 2027, faixas, IOF, empates e validações';
END $$;
RESET ROLE;
SET ROLE anon;
DO $$ BEGIN PERFORM financas.cdi_atual_aa(); RAISE EXCEPTION 'anon executou';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
RESET ROLE;
