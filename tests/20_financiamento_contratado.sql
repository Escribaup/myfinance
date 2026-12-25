-- Suíte 20 — Financiamentos só com o que está contratado (0022). Dados fictícios.
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-000000000020';
SET financas.hoje = '2026-12-25';
SELECT financas.criar_familia('Família contrato') AS fam \gset
SELECT set_config('t.fam', :'fam', false);
RESET ROLE;
UPDATE financas.categorias SET atividade = 'financiamento' WHERE familia_id = :'fam' AND codigo = '5.11.1.02';
SET ROLE authenticated;
CREATE FUNCTION pg_temp.c(cod text) RETURNS uuid LANGUAGE sql AS $$ SELECT financas.conta_codigo(current_setting('t.fam')::uuid, cod) $$;
CREATE FUNCTION pg_temp.lanc(d date, pt jsonb, t text DEFAULT 'normal') RETURNS uuid LANGUAGE sql AS $$
  SELECT financas.registrar(jsonb_build_object('familia_id', current_setting('t.fam'), 'tipo', t, 'data_competencia', d, 'data_pagamento', d, 'descricao', 'teste', 'partidas', pt)) $$;
CREATE FUNCTION pg_temp.p(cod text, v numeric) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('conta_id', pg_temp.c(cod), CASE WHEN v > 0 THEN 'debito' ELSE 'credito' END, abs(v)) $$;
CREATE FUNCTION pg_temp.prev(cod text, m date) RETURNS numeric LANGUAGE sql AS $$
  SELECT previsto FROM financas.projecao_caixa(current_setting('t.fam')::uuid, m, m) p JOIN financas.categorias k ON k.id = p.categoria_id WHERE k.codigo = cod $$;
DO $$
DECLARE f uuid := current_setting('t.fam'); k uuid; m date; r record;
BEGIN
  PERFORM pg_temp.lanc('2026-11-01', jsonb_build_array(pg_temp.p('1.1.1.01', 50000), pg_temp.p('1.2.2.01', 100000), pg_temp.p('2.2.2.01', -100000), pg_temp.p('3.1.1.01', -50000)), 'abertura');
  PERFORM pg_temp.lanc('2026-11-11', jsonb_build_array(pg_temp.p('2.2.2.01', 100), pg_temp.p('5.10.1.04', 900), pg_temp.p('5.11.1.02', 50), pg_temp.p('1.1.1.01', -1050)));
  PERFORM pg_temp.lanc('2026-12-11', jsonb_build_array(pg_temp.p('2.2.2.01', 104), pg_temp.p('5.10.1.04', 890), pg_temp.p('5.11.1.02', 48), pg_temp.p('1.1.1.01', -1042)));
  PERFORM pg_temp.lanc('2026-12-01', jsonb_build_array(pg_temp.p('5.10.1.04', 7), pg_temp.p('1.1.1.01', -7)));      -- juros avulsos
  PERFORM pg_temp.lanc('2026-11-15', jsonb_build_array(pg_temp.p('2.2.1.01', 500), pg_temp.p('1.1.1.01', -500)));  -- empréstimo que se repete: não é previsto
  PERFORM pg_temp.lanc('2026-12-15', jsonb_build_array(pg_temp.p('2.2.1.01', 500), pg_temp.p('1.1.1.01', -500)));
  PERFORM pg_temp.lanc('2026-12-16', jsonb_build_array(pg_temp.p('5.02.1.01', 600), pg_temp.p('1.1.1.01', -600))); -- operacional segue pela média
  k := financas.criar_cartao(f, 'Cartão', 20, 28, 9000, pg_temp.c('1.1.1.01'));
  PERFORM financas.compra_cartao(k, '2026-12-05', 'Sofá', 300, pg_temp.c('5.08.2.01'), 3);

  FOREACH m IN ARRAY ARRAY['2027-01-01','2027-12-01']::date[] LOOP
    ASSERT (pg_temp.prev('P.3.2.02', m), pg_temp.prev('5.10.1.04', m), pg_temp.prev('5.11.1.02', m)) = (-104, -890, -48), 'última parcela, sem média nem juros avulsos';
    ASSERT pg_temp.prev('P.3.2.01', m) IS NULL, 'empréstimo não é previsto';
    ASSERT pg_temp.prev('5.02.1.01', m) = -300;
  END LOOP;
  ASSERT pg_temp.prev('P.3.1.01', '2027-01-01') = -100 AND pg_temp.prev('P.3.1.01', '2027-02-01') = -100;
  ASSERT pg_temp.prev('P.3.1.01', '2027-06-01') IS NULL, 'acabaram as parcelas contratadas';
  -- quitado: some da previsão
  PERFORM pg_temp.lanc('2026-12-20', jsonb_build_array(pg_temp.p('2.2.2.01', 99796), pg_temp.p('1.2.2.01', -99796)));
  ASSERT pg_temp.prev('P.3.2.02', '2027-01-01') IS NULL AND pg_temp.prev('5.11.1.02', '2027-01-01') IS NULL, 'quitado';
  FOR r IN SELECT * FROM financas.fluxo_caixa_resumo(f, '2026-11-01', '2027-12-31') LOOP
    ASSERT r.saldo_inicial + r.entradas - r.saidas = r.saldo_final;
  END LOOP;
  RAISE NOTICE '✔ financiamentos: só o contratado';
END $$;
