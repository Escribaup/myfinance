-- Ponte com investimentos.carteira (schema legado simulado com dados no formato real)
\set QUIET on
\echo '(schema legado simulado para o teste)'
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
SET financas.hoje = '2026-12-31';
SELECT financas.criar_familia('Família teste ponte') AS fam \gset
\echo '(a ponte é operação de administrador: roda como service_role)'
SET ROLE service_role;
SELECT legado_id IS NOT NULL ok, classe, valor, destino, acao FROM financas.importar_carteira_legado(:'fam', true);
SELECT count(*) FILTER (WHERE acao = 'importado') AS importados FROM financas.importar_carteira_legado(:'fam', false) \gset
SELECT count(*) FILTER (WHERE acao = 'já importado') AS repetidos FROM financas.importar_carteira_legado(:'fam', false) \gset
SET ROLE authenticated;
SELECT secao, codigo, nome, valor FROM financas.balanco(:'fam', '2026-12-31') WHERE secao = 'TOTAIS';
CREATE TEMP TABLE _p AS SELECT :'fam'::uuid fam, :importados::int imp, :repetidos::int rep;
DO $$ DECLARE p _p; BEGIN SELECT * INTO p FROM _p;
  ASSERT p.imp = 3 AND p.rep = 3, format('importados %s, repetidos %s', p.imp, p.rep);
  ASSERT (SELECT valor FROM financas.balanco(p.fam, '2026-12-31') WHERE codigo = 'T.A') = 101159.28 + 10054.60 + 501.48, 'ativo importado';
  ASSERT (SELECT valor FROM financas.balanco(p.fam, '2026-12-31') WHERE codigo = 'T.CHK') = 0, 'balanço';
  RAISE NOTICE '✔ ponte legado: prévia, importação idempotente (2ª execução = já importado), caixa ignorado, balanço fecha';
END $$;
RESET ROLE;
