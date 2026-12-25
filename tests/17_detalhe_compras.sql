-- Suíte 17 — Detalhe do fluxo mostra a compra (0019). Dados fictícios.
\set QUIET on
SET financas.hoje = '2026-12-25';
DO $$
DECLARE d text; n int := 0; fam uuid;
BEGIN
  ASSERT financas._descricao_compra('BAR  TESTE','compra_cartao','2026-11-17',1,1) = 'BAR TESTE · 17/11';
  ASSERT financas._descricao_compra('LOJA (10x)','compra_cartao','2026-11-21',2,10) = 'LOJA · 21/11 · parcela 2/10';
  ASSERT financas._descricao_compra('Saldo de abertura — FIOS (parcelas 6–8/8)','abertura','2026-11-01',2,3) = 'FIOS · parcela 7/8';
  ASSERT financas._descricao_compra('Saldo de abertura — PADARIA','abertura','2026-11-01',1,1) = 'PADARIA';
  ASSERT financas._descricao_compra(NULL,NULL,NULL,NULL,NULL) IS NULL;
  FOR fam IN SELECT id FROM financas.familias LOOP
    FOR d IN SELECT descricao FROM financas.fluxo_caixa_detalhe(fam,'2025-01-01','2028-12-31') x
              WHERE fatura_id IS NOT NULL AND EXISTS (SELECT 1 FROM financas.v_fatura_composicao c WHERE c.fatura_id = x.fatura_id) LOOP
      ASSERT d IS NOT NULL, 'sem descrição';
      n := n + (d LIKE '% · %')::int;
    END LOOP;
  END LOOP;
  ASSERT n > 5;
  RAISE NOTICE '✔ detalhe: % itens de fatura com o nome da compra', n;
END $$;
