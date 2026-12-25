-- Suíte 21 — DRE por categorias (0023). Dados fictícios.
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-000000000021';
SELECT financas.criar_familia('Família DRE') AS fam \gset
SELECT set_config('t.fam', :'fam', false);
CREATE FUNCTION pg_temp.l(d date, pt jsonb, t text DEFAULT 'normal') RETURNS uuid LANGUAGE sql AS $$
  SELECT financas.registrar(jsonb_build_object('familia_id', current_setting('t.fam'), 'tipo', t, 'data_competencia', d, 'data_pagamento', d, 'descricao', 'teste',
   'partidas', (SELECT jsonb_agg(jsonb_build_object('conta_id', financas.conta_codigo(current_setting('t.fam')::uuid, e->>0), CASE WHEN (e->>1)::numeric > 0 THEN 'debito' ELSE 'credito' END, abs((e->>1)::numeric))) FROM jsonb_array_elements(pt) e))) $$;
CREATE FUNCTION pg_temp.v(m date, q text) RETURNS numeric LANGUAGE sql AS $$
  SELECT sum(valor) FROM financas.dre_categorias(current_setting('t.fam')::uuid, '2026-11-01', '2026-12-31') d
   WHERE d.mes = m AND q = CASE tipo WHEN 'categoria' THEN categoria WHEN 'conta' THEN categoria||':'||codigo WHEN 'classe' THEN categoria||'/'||classe ELSE codigo END $$;
DO $$
DECLARE f uuid := current_setting('t.fam'); n date := '2026-11-01'; x uuid;
BEGIN
  PERFORM pg_temp.l('2026-11-01', '[["1.1.1.01",50000],["2.2.2.01",-40000],["3.1.1.01",-10000]]', 'abertura');
  PERFORM pg_temp.l('2026-11-05', '[["1.1.1.01",9000],["4.01.2.03",-9000]]');                       -- distribuição de lucros
  PERFORM pg_temp.l('2026-11-06', '[["5.02.1.01",1000],["1.1.1.01",-1000]]');
  PERFORM pg_temp.l('2026-11-07', '[["1.1.2.01",5000],["1.1.1.01",-5000]]');                        -- aplicação
  PERFORM pg_temp.l('2026-11-20', '[["1.1.1.01",2050],["1.1.2.01",-2000],["4.02.1.01",-50]]');      -- resgate com rendimento
  PERFORM pg_temp.l('2026-11-21', '[["5.09.1.03",8],["1.1.1.01",-8]]');                             -- IR da aplicação
  PERFORM pg_temp.l('2026-11-11', '[["2.2.2.01",300],["5.10.1.04",700],["1.1.1.01",-1000]]');       -- parcela: amortização + juros
  PERFORM pg_temp.l('2026-12-11', '[["2.2.2.01",310],["5.10.1.04",690],["1.1.1.01",-1000]]');
  x := pg_temp.l('2026-12-12', '[["2.2.2.01",999],["1.1.1.01",-999]]');
  PERFORM financas.estornar(x, 'teste', '2026-12-12');

  ASSERT pg_temp.v(n,'operacional') = 8000 AND pg_temp.v(n,'operacional/receita') = 9000 AND pg_temp.v(n,'operacional/despesa') = -1000;
  ASSERT pg_temp.v(n,'operacional:4.01.2.03') = 9000, 'distribuição de lucros no operacional';
  ASSERT pg_temp.v(n,'investimento') = 50, 'só o rendimento: aplicação e resgate não entram';
  ASSERT pg_temp.v(n,'financiamento') = -700, 'só os juros: a amortização não entra';
  ASSERT pg_temp.v(n,'tributos') = -8;
  ASSERT pg_temp.v(n,'AF') = 8050 AND pg_temp.v(n,'RL') = 7342;
  ASSERT pg_temp.v(n,'AMORT') = -300 AND pg_temp.v('2026-12-01','AMORT') = -310, 'nota sem estornos';
  ASSERT pg_temp.v('2026-12-01','investimento') = 0 AND pg_temp.v('2026-12-01','RL') = -690;
  -- período único = soma dos meses
  ASSERT (SELECT valor FROM financas.dre_categorias(f,'2026-11-01','2026-12-31',false) WHERE codigo = 'RL') = 6652;
  ASSERT (SELECT count(*) FROM financas.dre_categorias(f,'2026-11-01','2026-12-31',false) WHERE mes IS NOT NULL) = 0;
END $$;
-- em todas as famílias: mesmo resultado da DRE antiga, categorias somam o líquido e só há contas 4 e 5
RESET ROLE;
DO $$
DECLARE r record; a numeric; b numeric; c numeric; d numeric; n int := 0;
BEGIN
  FOR r IN SELECT fa.id, m::date AS i, (m + interval '1 month - 1 day')::date AS f FROM financas.familias fa, generate_series('2026-10-01'::date,'2027-03-01','1 month') m LOOP
    SELECT valor INTO a FROM financas.dre(r.id, r.i, r.f) WHERE codigo = 'R';
    SELECT coalesce(sum(valor) FILTER (WHERE codigo = 'RL'),0), coalesce(sum(valor) FILTER (WHERE tipo = 'categoria'),0), coalesce(sum(valor) FILTER (WHERE tipo = 'conta' AND nivel = 4),0)
      INTO b, c, d FROM financas.dre_categorias(r.id, r.i, r.f);
    ASSERT a = b AND b = c AND c = d, format('%s %s: %s %s %s %s', r.id, r.i, a, b, c, d);
    IF a <> 0 THEN n := n + 1; END IF;
    ASSERT NOT EXISTS (SELECT 1 FROM financas.dre_categorias(r.id, r.i, r.f) WHERE tipo = 'conta' AND codigo !~ '^[45]');
  END LOOP;
  ASSERT n > 5;
  RAISE NOTICE '✔ DRE por categorias: % meses conferidos com a DRE atual', n;
END $$;
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
DO $$ BEGIN ASSERT (SELECT count(*) FROM financas.dre_categorias(current_setting('t.fam')::uuid,'2026-11-01','2026-12-31')) = 0, 'outro usuário'; END $$;
