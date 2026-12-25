-- =============================================================================
-- Suíte 14 — Fluxo de caixa: categorias próprias, estornos e saldos (0016). Dados fictícios.
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
SET financas.hoje = '2026-12-20';
SELECT financas.criar_familia('Família teste fluxo') AS fam \gset
SELECT set_config('t.fam', :'fam', false);

DO $$
DECLARE f uuid := current_setting('t.fam'); c1 uuid := financas.conta_codigo(f,'1.1.1.01'); c2 uuid := financas.conta_codigo(f,'1.1.1.03');
        pl uuid := financas.conta_codigo(f,'3.1.1.01'); sal uuid := financas.conta_codigo(f,'4.01.1.01');
        gd uuid; rf uuid; tr uuid; l uuid; r record; n int; k uuid;
BEGIN
  -- conta nova ganha categoria própria
  gd := financas.criar_conta(f, '5.12.1', 'Gastos diversos');
  rf := financas.criar_conta(f, '1.2.2', 'Reforma', 'bens');
  ASSERT (SELECT k1.nome = 'Gastos diversos' AND k1.codigo = '5.12.1.03' FROM financas.contas c JOIN financas.categorias k1 ON k1.id = c.categoria_id WHERE c.id = gd);
  ASSERT (SELECT k1.nome = 'Reforma' AND k1.codigo = 'P.2.1.05' FROM financas.contas c JOIN financas.categorias k1 ON k1.id = c.categoria_id WHERE c.id = rf);
  SELECT id INTO k FROM financas.categorias WHERE familia_id = f AND papel = 'transferencia';
  tr := financas.criar_conta(f, '1.1.3', 'Transferências entre contas próprias', 'valores_receber', k);

  -- abertura no 1º dia do mês, salário, gasto, estorno, transferência própria de ida e volta
  PERFORM financas.registrar(jsonb_build_object('familia_id',f,'tipo','abertura','data_competencia','2026-11-01','data_pagamento','2026-11-01','descricao','Abertura',
    'partidas', jsonb_build_array(jsonb_build_object('conta_id',c1,'debito',1000), jsonb_build_object('conta_id',pl,'credito',1000))));
  PERFORM financas.registrar(jsonb_build_object('familia_id',f,'data_competencia','2026-11-05','data_pagamento','2026-11-05','descricao','Salário',
    'partidas', jsonb_build_array(jsonb_build_object('conta_id',c1,'debito',500), jsonb_build_object('conta_id',sal,'credito',500))));
  PERFORM financas.registrar(jsonb_build_object('familia_id',f,'data_competencia','2026-11-06','data_pagamento','2026-11-06','descricao','Gasto',
    'partidas', jsonb_build_array(jsonb_build_object('conta_id',gd,'debito',120), jsonb_build_object('conta_id',c1,'credito',120))));
  l := financas.registrar(jsonb_build_object('familia_id',f,'data_competencia','2026-11-07','data_pagamento','2026-11-07','descricao','Errado',
    'partidas', jsonb_build_array(jsonb_build_object('conta_id',gd,'debito',300), jsonb_build_object('conta_id',c1,'credito',300))));
  PERFORM financas.estornar(l, 'teste', '2026-11-07');
  PERFORM financas.registrar(jsonb_build_object('familia_id',f,'data_competencia','2026-11-08','data_pagamento','2026-11-08','descricao','Saiu de uma conta',
    'partidas', jsonb_build_array(jsonb_build_object('conta_id',tr,'debito',200), jsonb_build_object('conta_id',c1,'credito',200))));
  PERFORM financas.registrar(jsonb_build_object('familia_id',f,'data_competencia','2026-11-08','data_pagamento','2026-11-08','descricao','Entrou na outra',
    'partidas', jsonb_build_array(jsonb_build_object('conta_id',c2,'debito',200), jsonb_build_object('conta_id',tr,'credito',200))));
  -- estorno em mês diferente permanece nos dois meses
  l := financas.registrar(jsonb_build_object('familia_id',f,'data_competencia','2026-11-20','data_pagamento','2026-11-20','descricao','Estornado depois',
    'partidas', jsonb_build_array(jsonb_build_object('conta_id',gd,'debito',50), jsonb_build_object('conta_id',c1,'credito',50))));
  PERFORM financas.estornar(l, 'teste', '2026-12-02');

  SELECT * INTO r FROM financas.fluxo_caixa_resumo(f,'2026-11-01','2026-12-31') WHERE mes = '2026-11-01';
  ASSERT (r.saldo_inicial, r.entradas, r.saidas, r.saldo_final) = (1000, 500, 170, 1330), format('nov: %s', r);
  SELECT * INTO r FROM financas.fluxo_caixa_resumo(f,'2026-11-01','2026-12-31') WHERE mes = '2026-12-01';
  ASSERT (r.saldo_inicial, r.entradas, r.saidas, r.saldo_final) = (1330, 50, 0, 1380), format('dez: %s', r);
  ASSERT NOT r.projetado;
  SELECT count(*) INTO n FROM financas.fluxo_caixa_detalhe(f,'2026-11-01','2026-11-30') WHERE descricao ILIKE '%Errado%';
  ASSERT n = 0, 'par estornado no mês fora do detalhe';
END $$;

-- Em todas as famílias: fecha mês a mês, bate com o saldo contábil e com o líquido do fluxo
RESET ROLE;
DO $$
DECLARE fam uuid; r record; ant numeric; liq numeric; n int := 0; prev int := 0; sini numeric;
BEGIN
  FOR fam IN SELECT id FROM financas.familias LOOP
    ant := NULL;
    FOR r IN SELECT * FROM financas.fluxo_caixa_resumo(fam,'2026-10-01','2027-06-30') LOOP
      n := n + 1;
      ASSERT r.saldo_inicial + r.entradas - r.saidas = r.saldo_final, format('não fecha: %s', r);
      SELECT coalesce(sum(liquido),0) INTO liq FROM financas.fluxo_caixa(fam, r.mes, (r.mes + interval '1 month - 1 day')::date) WHERE nivel = 0;
      ASSERT abs(liq - r.liquido) <= 0.01, format('líquido %s x %s', liq, r);
      IF r.projetado THEN prev := prev + 1;
      ELSE ASSERT abs(r.saldo_final - financas.saldo_disponivel(fam, (r.mes + interval '1 month - 1 day')::date)) <= 0.01, format('saldo contábil: %s', r); END IF;
      -- a mesma linha pedida sozinha dá o mesmo saldo inicial
      SELECT saldo_inicial INTO sini FROM financas.fluxo_caixa_resumo(fam, r.mes, r.mes);
      ASSERT abs(sini - r.saldo_inicial) <= 0.01, format('inicial depende do período: %s x %s', sini, r);
    END LOOP;
  END LOOP;
  ASSERT n > 0 AND prev > 0, 'sem meses com previsão para testar';
  RAISE NOTICE '✔ fluxo: % meses conferidos, % com projeção', n, prev;
END $$;
