-- Suíte 19 — fluxo_caixa_tela devolve exatamente o que as três consultas devolvem (0021). Dados fictícios.
\set QUIET on
DO $$
DECLARE f uuid; j jsonb; n int := 0; ls int := 0; a date := '2026-11-01'; b date := '2027-12-31';
BEGIN
  PERFORM set_config('financas.hoje', '2026-12-25', true);
  FOR f IN SELECT id FROM financas.familias LOOP
    j := financas.fluxo_caixa_tela(f, a, b);
    ASSERT j -> 'linhas' = coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.mes, x.natureza, x.ordem) FROM financas.fluxo_caixa_atividades(f, a, b) x), '[]');
    ASSERT j -> 'resumo' = coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.mes) FROM financas.fluxo_caixa_resumo(f, a, b) x), '[]');
    ASSERT j -> 'projecao' = coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.mes, x.categoria_id) FROM financas.projecao_caixa(f, a, b) x), '[]');
    ASSERT jsonb_array_length(j -> 'resumo') = 14;
    -- pedir por blocos de meses dá as mesmas linhas que pedir o período inteiro
    ASSERT (SELECT coalesce(sum((x ->> 'valor')::numeric), 0) FROM jsonb_array_elements(j -> 'linhas') x WHERE x ->> 'nivel' = '3')
         = (SELECT coalesce(sum(x.valor), 0) FROM (SELECT * FROM financas.fluxo_caixa_atividades(f, a, '2027-02-28')
              UNION ALL SELECT * FROM financas.fluxo_caixa_atividades(f, '2027-03-01', b)) x WHERE x.nivel = 3);
    n := n + 1; ls := ls + jsonb_array_length(j -> 'linhas');
  END LOOP;
  ASSERT n > 5 AND ls > 0;
  RAISE NOTICE '✔ tela: % famílias e % linhas idênticas às consultas separadas', n, ls;
END $$;
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000aa';
DO $$ BEGIN
  ASSERT (financas.fluxo_caixa_tela((SELECT gen_random_uuid()), '2026-11-01', '2026-12-31') -> 'linhas') = '[]', 'família alheia';
END $$;
RESET ROLE;
DO $$ BEGIN ASSERT NOT has_function_privilege('anon', 'financas.fluxo_caixa_tela(uuid,date,date)', 'execute'); END $$;
