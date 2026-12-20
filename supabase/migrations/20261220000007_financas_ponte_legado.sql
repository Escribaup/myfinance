-- =============================================================================
-- Finanças Julio — 0007 · Ponte com o schema legado `investimentos` (julio-hub)
-- O schema `investimentos` NÃO é compatível para reuso direto: não tem
-- familia_id/user_id, está com RLS desligado e guarda snapshots livres
-- (classe_ativo + descrição) em vez de ativos com fluxos. A ponte importa o
-- snapshot mais recente como saldos de abertura (D ativo / C Patrimônio de
-- abertura), é idempotente (ativos.origem_legado) e só é criada se o schema
-- existir no mesmo banco. Nada é alterado no legado.
-- =============================================================================
DO $do$
BEGIN
  IF to_regclass('investimentos.carteira') IS NULL THEN
    RAISE NOTICE 'Schema investimentos não encontrado: ponte não criada (ok em banco novo).';
    RETURN;
  END IF;
  EXECUTE $fn$
  CREATE OR REPLACE FUNCTION financas.importar_carteira_legado(p_familia uuid, p_somente_previa boolean DEFAULT true)
  RETURNS TABLE (legado_id uuid, classe text, descricao text, valor numeric, data date, destino text, acao text)
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $f$
  DECLARE r record; v_ativo uuid; v_pl uuid; v_dest text; v_liq boolean;
  BEGIN
    -- O legado não tem dono (sem user_id): só o administrador (service_role) importa,
    -- indicando a família de destino. Ver docs/modelo-contabil.md §10.
    IF NOT EXISTS (SELECT 1 FROM financas.familias WHERE id = p_familia) THEN
      RAISE EXCEPTION 'Família não encontrada';
    END IF;
    PERFORM set_config('financas.rpc', 'on', true);
    v_pl := (SELECT id FROM financas.contas WHERE familia_id = p_familia AND codigo = '3.1.1.01');
    FOR r IN SELECT c.id, c.classe_ativo, c.descricao, c.valor_atual, c.data_snapshot
               FROM investimentos.carteira c ORDER BY c.data_snapshot, c.valor_atual DESC LOOP
      v_liq := r.descricao ~* '(cofrinho|caixinha|liquidez|selic)';
      v_dest := CASE WHEN r.classe_ativo = 'caixa' THEN 'ignorado (caixa: lançar no disponível)'
                     WHEN v_liq THEN '1.1.2 Investimentos de liquidez' ELSE '1.2.1 Investimentos de longo prazo' END;
      legado_id := r.id; classe := r.classe_ativo; descricao := left(r.descricao, 120); valor := r.valor_atual;
      data := r.data_snapshot; destino := v_dest;
      IF EXISTS (SELECT 1 FROM financas.ativos WHERE familia_id = p_familia AND origem_legado = r.id) THEN
        acao := 'já importado';
      ELSIF r.classe_ativo = 'caixa' OR coalesce(r.valor_atual,0) <= 0 THEN
        acao := 'ignorado';
      ELSIF p_somente_previa THEN
        acao := 'importará';
      ELSE
        v_ativo := financas.criar_ativo(p_familia, left(regexp_replace(r.descricao, '^POSIÇÃO PARCIAL:?\s*', ''), 80),
                     CASE r.classe_ativo WHEN 'tesouro_direto' THEN 'tesouro' WHEN 'fundo' THEN 'fundo'
                                         WHEN 'cripto' THEN 'outro' ELSE 'cdb' END,
                     v_liq, r.data_snapshot, 0, v_pl, 'cdi', 100,
                     CASE WHEN r.descricao ~* '\m(LCA|LCI)\M' THEN 'isento'
                          WHEN r.classe_ativo IN ('cripto') THEN 'outro' ELSE 'regressivo' END::financas.regime_ir);
        UPDATE financas.ativos SET origem_legado = r.id WHERE id = v_ativo;
        PERFORM financas.registrar(jsonb_build_object('familia_id', p_familia, 'tipo', 'abertura',
          'data_competencia', r.data_snapshot, 'descricao', 'Saldo de abertura (importado do legado)',
          'partidas', jsonb_build_array(
            jsonb_build_object('conta_id', (SELECT conta_id FROM financas.ativos WHERE id = v_ativo), 'debito', r.valor_atual),
            jsonb_build_object('conta_id', v_pl, 'credito', r.valor_atual))));
        INSERT INTO financas.posicoes (familia_id, ativo_id, data, valor_bruto) VALUES (p_familia, v_ativo, r.data_snapshot, r.valor_atual);
        acao := 'importado';
      END IF;
      RETURN NEXT;
    END LOOP;
  END $f$;
  $fn$;
  EXECUTE 'REVOKE EXECUTE ON FUNCTION financas.importar_carteira_legado(uuid, boolean) FROM public, anon, authenticated';
  EXECUTE 'GRANT EXECUTE ON FUNCTION financas.importar_carteira_legado(uuid, boolean) TO service_role';
END $do$;
