-- =============================================================================
-- 0020 — Leitura mais rápida: a permissão é calculada uma vez por consulta
--  Antes, cada linha lida chamava eh_membro(); isso era cerca de 85% do tempo dos relatórios e
--  derrubava as telas quando várias consultas rodavam juntas ("statement timeout").
--  Agora a lista de famílias do usuário é lida uma vez e comparada com as linhas.
-- A regra é a mesma: só quem é membro da família lê. Escrita, dados e funções não mudam.
--
-- DOWN (nesta ordem):
--   ALTER POLICY ativos_sel ON financas.ativos USING (financas.eh_membro(familia_id));
--   ALTER POLICY cartoes_sel ON financas.cartoes USING (financas.eh_membro(familia_id));
--   ALTER POLICY categorias_sel ON financas.categorias USING (financas.eh_membro(familia_id));
--   ALTER POLICY classificacoes_ia_sel ON financas.classificacoes_ia USING (financas.eh_membro(familia_id));
--   ALTER POLICY config_familia_sel ON financas.config_familia USING (financas.eh_membro(familia_id));
--   ALTER POLICY contas_sel ON financas.contas USING (financas.eh_membro(familia_id));
--   ALTER POLICY contas_externas_sel ON financas.contas_externas USING (financas.eh_membro(familia_id));
--   ALTER POLICY familias_sel ON financas.familias USING (financas.eh_membro(id));
--   ALTER POLICY faturas_sel ON financas.faturas USING (financas.eh_membro(familia_id));
--   ALTER POLICY fornecedores_info_sel ON financas.fornecedores_info USING (financas.eh_membro(familia_id));
--   ALTER POLICY importacao_itens_sel ON financas.importacao_itens USING (financas.eh_membro(familia_id));
--   ALTER POLICY importacoes_sel ON financas.importacoes USING (financas.eh_membro(familia_id));
--   ALTER POLICY lancamentos_sel ON financas.lancamentos USING (financas.eh_membro(familia_id));
--   ALTER POLICY mapa_categoria_externa_sel ON financas.mapa_categoria_externa USING (financas.eh_membro(familia_id));
--   ALTER POLICY membros_sel ON financas.membros USING (financas.eh_membro(familia_id));
--   ALTER POLICY orc_sel ON financas.orcamentos USING (financas.eh_membro(familia_id));
--   ALTER POLICY parcelas_sel ON financas.parcelas USING (financas.eh_membro(familia_id));
--   ALTER POLICY partidas_sel ON financas.partidas USING (financas.eh_membro(familia_id));
--   ALTER POLICY posicoes_sel ON financas.posicoes USING (financas.eh_membro(familia_id));
--   ALTER POLICY reclass_sel ON financas.reclassificacoes USING (financas.eh_membro(familia_id));
--   ALTER POLICY regras_sel ON financas.regras USING (financas.eh_membro(familia_id));
--   ALTER POLICY transacoes_externas_sel ON financas.transacoes_externas USING (financas.eh_membro(familia_id));
--   DROP FUNCTION financas._minhas_familias();
-- =============================================================================

CREATE FUNCTION financas._minhas_familias() RETURNS SETOF uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT m.familia_id FROM financas.membros m WHERE m.user_id = auth.uid();
$$;
REVOKE EXECUTE ON FUNCTION financas._minhas_familias() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION financas._minhas_familias() TO authenticated, service_role;

ALTER POLICY ativos_sel ON financas.ativos USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY cartoes_sel ON financas.cartoes USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY categorias_sel ON financas.categorias USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY classificacoes_ia_sel ON financas.classificacoes_ia USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY config_familia_sel ON financas.config_familia USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY contas_sel ON financas.contas USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY contas_externas_sel ON financas.contas_externas USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY familias_sel ON financas.familias USING (id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY faturas_sel ON financas.faturas USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY fornecedores_info_sel ON financas.fornecedores_info USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY importacao_itens_sel ON financas.importacao_itens USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY importacoes_sel ON financas.importacoes USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY lancamentos_sel ON financas.lancamentos USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY mapa_categoria_externa_sel ON financas.mapa_categoria_externa USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY membros_sel ON financas.membros USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY orc_sel ON financas.orcamentos USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY parcelas_sel ON financas.parcelas USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY partidas_sel ON financas.partidas USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY posicoes_sel ON financas.posicoes USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY reclass_sel ON financas.reclassificacoes USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY regras_sel ON financas.regras USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
ALTER POLICY transacoes_externas_sel ON financas.transacoes_externas USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
