-- Suíte 18 — Permissão de leitura calculada uma vez por consulta (0020). Dados fictícios.
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-000000000018';
SELECT financas.criar_familia('Família leitura') AS fam \gset
SELECT set_config('t.fam', :'fam', false);
RESET ROLE;
DO $$
DECLARE r record; u uuid; total bigint; visto bigint; n int := 0;
BEGIN
  -- nenhuma política de leitura voltou a chamar eh_membro linha a linha
  ASSERT NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'financas' AND cmd = 'SELECT' AND qual LIKE '%eh_membro%');
  -- cada usuário vê exatamente as linhas das famílias dele, em todas as tabelas
  FOR u IN SELECT DISTINCT user_id FROM financas.membros UNION SELECT gen_random_uuid() LOOP
    FOR r IN SELECT p.tablename AS t, CASE p.tablename WHEN 'familias' THEN 'id' ELSE 'familia_id' END AS col
               FROM pg_policies p WHERE p.schemaname = 'financas' AND p.qual LIKE '%_minhas_familias%' LOOP
      PERFORM set_config('request.jwt.claim.sub', u::text, true);
      EXECUTE format('SELECT count(*) FROM financas.%I WHERE %I IN (SELECT familia_id FROM financas.membros WHERE user_id = %L)', r.t, r.col, u) INTO total;
      SET LOCAL ROLE authenticated;
      EXECUTE format('SELECT count(*) FROM financas.%I', r.t) INTO visto;
      RESET ROLE;
      ASSERT visto = total, format('%s: usuário %s vê %s de %s', r.t, u, visto, total);
      n := n + 1;
    END LOOP;
  END LOOP;
  ASSERT n > 100;
  RAISE NOTICE '✔ leitura: % combinações de usuário e tabela com o mesmo acesso', n;
END $$;
SET ROLE anon;
DO $$ BEGIN
  PERFORM count(*) FROM financas.lancamentos;
  RAISE EXCEPTION 'anon leu lançamentos';
EXCEPTION WHEN insufficient_privilege THEN NULL; END $$;
