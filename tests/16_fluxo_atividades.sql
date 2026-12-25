-- =============================================================================
-- Suíte 16 — Fluxo de caixa por atividade (0018). Dados fictícios.
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
SET financas.hoje = '2026-11-28';
SELECT financas.criar_familia('Família teste atividades') AS fam \gset
SELECT set_config('t.fam', :'fam', false);
CREATE FUNCTION pg_temp.l(deb text, cre text, v numeric, t text DEFAULT 'normal') RETURNS uuid LANGUAGE sql AS $$
  SELECT financas.registrar(jsonb_build_object('familia_id', current_setting('t.fam'), 'tipo', t, 'data_competencia', '2026-11-10', 'data_pagamento', '2026-11-10', 'descricao', 'teste',
    'partidas', jsonb_build_array(jsonb_build_object('conta_id', financas.conta_codigo(current_setting('t.fam')::uuid, deb), 'debito', v),
                                  jsonb_build_object('conta_id', financas.conta_codigo(current_setting('t.fam')::uuid, cre), 'credito', v)))) $$;
CREATE FUNCTION pg_temp.v(a text, s text DEFAULT NULL) RETURNS numeric LANGUAGE sql AS $$
  SELECT coalesce(sum(valor), 0) FROM financas.fluxo_caixa_atividades(current_setting('t.fam')::uuid, '2026-11-01', '2026-11-30')
   WHERE atividade = a AND nivel = CASE WHEN s IS NULL THEN 0 ELSE 1 END AND sentido IS NOT DISTINCT FROM s $$;
DO $$
BEGIN
  PERFORM pg_temp.l('1.1.1.01','3.1.1.01',1000,'abertura');
  PERFORM pg_temp.l('1.1.1.01','4.01.1.01',5000);
  PERFORM pg_temp.l('4.01.1.01','1.1.1.01',200);     -- devolução reduz a receita
  PERFORM pg_temp.l('5.02.1.01','1.1.1.01',900);
  PERFORM pg_temp.l('1.1.1.01','5.02.1.01',100);     -- reembolso reduz a despesa
  PERFORM pg_temp.l('1.1.2.01','1.1.1.01',700);      -- aplicação
  PERFORM pg_temp.l('1.1.1.01','1.1.2.01',300);      -- resgate
  PERFORM pg_temp.l('1.1.1.01','4.02.1.01',10);      -- rendimento
  PERFORM pg_temp.l('1.1.1.01','2.1.2.01',2000);     -- empréstimo tomado
  PERFORM pg_temp.l('2.1.2.01','1.1.1.01',500);
  PERFORM pg_temp.l('5.10.1.04','1.1.1.01',50);      -- juros
  PERFORM pg_temp.l('1.1.1.03','1.1.1.01',400);      -- entre contas próprias
  ASSERT (pg_temp.v('operacional','entradas'), pg_temp.v('operacional','saidas'), pg_temp.v('operacional')) = (4800, -800, 4000);
  ASSERT (pg_temp.v('investimento','entradas'), pg_temp.v('investimento','saidas'), pg_temp.v('investimento')) = (310, -700, -390);
  ASSERT (pg_temp.v('financiamento','entradas'), pg_temp.v('financiamento','saidas'), pg_temp.v('financiamento')) = (2000, -550, 1450);
  ASSERT pg_temp.v('interna') = 0;
  -- exceção por categoria
  UPDATE financas.categorias SET atividade = 'operacional' WHERE familia_id = current_setting('t.fam')::uuid AND codigo = '5.10.1.04';
  ASSERT pg_temp.v('operacional') = 3950 AND pg_temp.v('financiamento') = 1500;
END $$;

-- em todas as famílias e meses: os três fluxos somam o total do mês e cada nível soma o anterior
RESET ROLE;
SET financas.hoje = '2026-12-25';
DO $$
DECLARE fam uuid; r record; n int := 0;
BEGIN
  FOR fam IN SELECT id FROM financas.familias LOOP
    FOR r IN SELECT m.mes, m.liquido, coalesce(sum(a.valor) FILTER (WHERE a.nivel = 0), 0) AS n0,
                    coalesce(sum(a.valor) FILTER (WHERE a.nivel = 0 AND a.atividade <> 'interna'), 0) AS x0,
                    coalesce(sum(a.valor) FILTER (WHERE a.nivel = 1), 0) AS n1, coalesce(sum(a.valor) FILTER (WHERE a.nivel = 2), 0) AS n2,
                    coalesce(sum(a.valor) FILTER (WHERE a.nivel = 3), 0) AS n3
               FROM financas.fluxo_caixa_resumo(fam, '2026-11-01', '2027-12-31') m
               LEFT JOIN financas.fluxo_caixa_atividades(fam, '2026-11-01', '2027-12-31') a ON a.mes = m.mes
              GROUP BY 1, 2 LOOP
      ASSERT r.liquido = r.n0 AND r.x0 = r.n1 AND r.n1 = r.n2 AND r.n2 = r.n3, format('%s: %s', fam, r);
      n := n + (r.n0 <> 0)::int;
    END LOOP;
  END LOOP;
  ASSERT n > 10;
  RAISE NOTICE '✔ atividades: % meses com movimento somam o total do mês', n;
END $$;
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM financas.fluxo_caixa_atividades(current_setting('t.fam')::uuid, '2026-11-01', '2026-11-30')) = 0, 'RLS';
END $$;
