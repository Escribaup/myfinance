-- =============================================================================
-- Suíte 15 — Projeção do fluxo de caixa (0017). Dados fictícios.
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
SET financas.hoje = '2026-12-25';
SELECT financas.criar_familia('Família teste projeção') AS fam \gset
SELECT set_config('t.fam', :'fam', false);

CREATE FUNCTION pg_temp.lanc(d date, deb text, cre text, v numeric, t text DEFAULT 'normal') RETURNS uuid LANGUAGE sql AS $$
  SELECT financas.registrar(jsonb_build_object('familia_id', current_setting('t.fam'), 'tipo', t, 'data_competencia', d, 'data_pagamento', d, 'descricao', 'teste',
    'partidas', jsonb_build_array(jsonb_build_object('conta_id', financas.conta_codigo(current_setting('t.fam')::uuid, deb), 'debito', v),
                                  jsonb_build_object('conta_id', financas.conta_codigo(current_setting('t.fam')::uuid, cre), 'credito', v)))) $$;
CREATE FUNCTION pg_temp.prev(cod text, m date) RETURNS numeric LANGUAGE sql AS $$
  SELECT previsto FROM financas.projecao_caixa(current_setting('t.fam')::uuid, m, m) p JOIN financas.categorias k ON k.id = p.categoria_id WHERE k.codigo = cod $$;

DO $$
DECLARE f uuid := current_setting('t.fam'); cat uuid; l uuid; r record; ant numeric; n int;
BEGIN
  PERFORM pg_temp.lanc('2026-11-01','1.1.1.01','3.1.1.01',1000,'abertura');
  PERFORM pg_temp.lanc('2026-11-05','1.1.1.01','4.01.1.01',5000);
  PERFORM pg_temp.lanc('2026-12-05','1.1.1.01','4.01.1.01',7000);
  PERFORM pg_temp.lanc('2026-11-10','5.02.1.01','1.1.1.01',800);      -- mercado: média 1.000
  PERFORM pg_temp.lanc('2026-12-10','5.02.1.01','1.1.1.01',1200);
  PERFORM pg_temp.lanc('2026-11-11','1.2.2.01','1.1.1.01',300);       -- bem que se repete: projeta
  PERFORM pg_temp.lanc('2026-12-11','1.2.2.01','1.1.1.01',300);
  PERFORM pg_temp.lanc('2026-11-12','1.2.2.02','1.1.1.01',900);       -- bem com valor muito diferente: não projeta
  PERFORM pg_temp.lanc('2026-12-12','1.2.2.02','1.1.1.01',100);
  l := pg_temp.lanc('2026-12-13','5.02.1.01','1.1.1.01',400);
  PERFORM financas.estornar(l, 'teste', '2026-12-13');
  PERFORM pg_temp.lanc('2026-12-14','5.02.2.01','2.2.1.01',500);      -- não passa pelo caixa: não projeta

  ASSERT pg_temp.prev('4.01.1.01','2027-03-01') = 6000;
  ASSERT pg_temp.prev('5.02.1.01','2027-03-01') = -1000;
  ASSERT pg_temp.prev('P.2.1.01','2027-12-01') = -300;
  ASSERT pg_temp.prev('P.2.1.02','2027-03-01') IS NULL;
  ASSERT pg_temp.prev('5.02.2.01','2027-03-01') IS NULL;
  ASSERT pg_temp.prev('5.02.1.01','2026-12-01') IS NULL, 'mês corrente depois do dia 20 não é projetado';
  ASSERT pg_temp.prev('5.02.1.01','2028-01-01') IS NULL, 'horizonte de 12 meses';

  -- ajuste do usuário, repetição e volta ao histórico
  SELECT id INTO cat FROM financas.categorias WHERE familia_id = f AND codigo = '5.02.1.01';
  ASSERT financas.ajustar_projecao(f, cat, '2027-02-01', -1500, '2027-04-15') = 3;
  ASSERT pg_temp.prev('5.02.1.01','2027-01-01') = -1000 AND pg_temp.prev('5.02.1.01','2027-04-01') = -1500 AND pg_temp.prev('5.02.1.01','2027-05-01') = -1000;
  ASSERT financas.ajustar_projecao(f, cat, '2027-03-01', 0) = 1;
  ASSERT pg_temp.prev('5.02.1.01','2027-03-01') = 0;
  ASSERT financas.ajustar_projecao(f, cat, '2027-03-01', NULL) = 1;
  ASSERT pg_temp.prev('5.02.1.01','2027-03-01') = -1000;
  BEGIN PERFORM financas.ajustar_projecao(f, cat, '2027-03-01', 10); ASSERT false, 'sinal'; EXCEPTION WHEN raise_exception THEN NULL; END;
  BEGIN PERFORM financas.ajustar_projecao(f, cat, '2026-11-01', -10); ASSERT false, 'passado'; EXCEPTION WHEN raise_exception THEN NULL; END;
  BEGIN PERFORM financas.ajustar_projecao(f, cat, '2028-06-01', -10); ASSERT false, 'horizonte'; EXCEPTION WHEN raise_exception THEN NULL; END;

  -- resumo fecha e encadeia: dez 1000+12000−3600 = 9.400; jan +6000−1300
  ant := NULL;
  FOR r IN SELECT * FROM financas.fluxo_caixa_resumo(f,'2026-11-01','2027-12-31') LOOP
    ASSERT r.saldo_inicial + r.entradas - r.saidas = r.saldo_final AND (ant IS NULL OR ant = r.saldo_inicial), format('%s', r);
    ant := r.saldo_final;
    IF r.mes = '2027-01-01' THEN ASSERT (r.saldo_inicial, r.entradas, r.saidas) = (9400, 6000, 1300), format('jan %s', r); END IF;
    SELECT coalesce(sum(liquido),0) INTO n FROM financas.fluxo_caixa(f, r.mes, r.mes) WHERE nivel = 0 AND natureza = 'previsto';
  END LOOP;
  -- período que começa no futuro parte do mesmo saldo projetado
  ASSERT (SELECT a.saldo_inicial = b.saldo_inicial FROM financas.fluxo_caixa_resumo(f,'2027-06-01','2027-06-30') a,
          financas.fluxo_caixa_resumo(f,'2026-11-01','2027-12-31') b WHERE b.mes = '2027-06-01');
END $$;

-- antes do dia 20, o mês corrente é projetado só pelo que falta
SET financas.hoje = '2026-12-12';
DO $$
BEGIN
  ASSERT pg_temp.prev('5.02.1.01','2026-12-01') = -1200, 'já gasto supera a média de novembro (800)';
  ASSERT pg_temp.prev('5.02.1.01','2027-01-01') = -800;
  ASSERT pg_temp.prev('4.01.1.01','2026-12-01') = 7000;
END $$;

-- parcelas: só as contratadas (0022), sem supor novas compras a prazo
SET financas.hoje = '2026-12-25';
SELECT financas.criar_familia('Família teste parcelas') AS fam \gset
SELECT set_config('t.fam', :'fam', false);
DO $$
DECLARE f uuid := current_setting('t.fam'); k uuid;
BEGIN
  PERFORM pg_temp.lanc('2026-11-05','5.02.1.01','1.1.1.01',10);
  k := financas.criar_cartao(f, 'Cartão teste', 20, 28, 9000, financas.conta_codigo(f,'1.1.1.01'));
  PERFORM financas.compra_cartao(k, '2026-12-05', 'Geladeira', 1200, financas.conta_codigo(f,'5.08.2.01'), 12);
  ASSERT pg_temp.prev('P.3.1.01','2027-01-01') = -100, pg_temp.prev('P.3.1.01','2027-01-01')::text;
  ASSERT pg_temp.prev('P.3.1.01','2027-02-01') = -100;
  ASSERT pg_temp.prev('P.3.1.01','2027-11-01') = -100;
  ASSERT pg_temp.prev('P.3.1.01','2027-12-01') IS NULL OR pg_temp.prev('P.3.1.01','2027-12-01') = -100;
  ASSERT pg_temp.prev('5.08.2.01','2027-01-01') IS NULL, 'compra parcelada não entra também na média da categoria';
END $$;

-- comprometido: a projeção nunca fica abaixo das faturas em aberto, em todas as famílias
RESET ROLE;
SET financas.hoje = '2026-12-25';
DO $$
DECLARE fam uuid; x int; tot int := 0;
BEGIN
  FOR fam IN SELECT id FROM financas.familias LOOP
    SELECT count(*) INTO x FROM financas.projecao_caixa(fam,'2027-01-01','2027-12-31') WHERE comprometido < 0 AND previsto > comprometido;
    ASSERT x = 0, 'previsto menor que o comprometido';
    SELECT count(*) INTO x FROM financas.projecao_caixa(fam,'2027-01-01','2027-12-31') WHERE comprometido < 0;
    tot := tot + x;
  END LOOP;
  ASSERT tot > 0;
  RAISE NOTICE '✔ projeção: % linhas com fatura comprometida conferidas', tot;
END $$;

-- outro usuário não ajusta nem lê
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
DO $$
BEGIN
  ASSERT (SELECT count(*) FROM financas.projecao_caixa(current_setting('t.fam')::uuid,'2027-01-01','2027-12-31')) = 0;
  BEGIN PERFORM financas.ajustar_projecao(current_setting('t.fam')::uuid, gen_random_uuid(), '2027-02-01', -1); ASSERT false, 'permissão';
  EXCEPTION WHEN raise_exception THEN NULL; END;
END $$;
