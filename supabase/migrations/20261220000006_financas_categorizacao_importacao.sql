-- =============================================================================
-- Finanças Julio — 0006 · Categorização automática, importação OFX/CSV,
--                         orçamento e painel inicial (saldo, PL, fatura, alertas)
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Normalização de descrições (base de regras e do aprendizado)
-- "PAG*Uber  Trip 12/06 PARC 01/06" → "PAG UBER TRIP"
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.normalizar(p text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT trim(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
           upper(translate(coalesce(p,''), 'áàâãäéèêëíìîïóòôõöúùûüçÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇ',
                                           'aaaaaeeeeiiiiooooouuuucAAAAAEEEEIIIIOOOOOUUUUC')),
           '\m(PARC(ELA)?\s*)?\d{1,2}\s*/\s*\d{1,2}\M', ' ', 'g'),   -- 01/06, PARC 01/06, datas dd/mm
           '[0-9]+', ' ', 'g'),                                     -- demais números
           '[^A-Z ]+', ' ', 'g'),                                   -- pontuação, *, -
           '\s+', ' ', 'g'));
$$;

-- ---------------------------------------------------------------------------
-- Regras
-- ---------------------------------------------------------------------------
CREATE TABLE financas.regras (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id         uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  nome               text NOT NULL,
  prioridade         int NOT NULL DEFAULT 100,      -- menor = avaliada antes
  ativo              boolean NOT NULL DEFAULT true,
  operador           text NOT NULL DEFAULT 'contem' CHECK (operador IN ('contem','comeca','termina','igual','regex')),
  padrao             text,                          -- sobre a descrição normalizada
  valor_min          numeric(14,2),
  valor_max          numeric(14,2),
  conta_financeira_id uuid REFERENCES financas.contas(id),   -- só para extrato/cartão X
  conta_destino_id   uuid NOT NULL REFERENCES financas.contas(id),
  renomear_para      text,
  vezes_aplicada     int NOT NULL DEFAULT 0,
  created_at         timestamptz NOT NULL DEFAULT now(),
  CHECK (padrao IS NOT NULL OR valor_min IS NOT NULL OR valor_max IS NOT NULL OR conta_financeira_id IS NOT NULL)
);
CREATE INDEX ON financas.regras(familia_id, prioridade);

CREATE OR REPLACE FUNCTION financas.regra_casa(r financas.regras, p_desc text, p_valor numeric, p_conta_fin uuid)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
  SELECT r.ativo
     AND (r.padrao IS NULL OR CASE r.operador
           WHEN 'contem'  THEN financas.normalizar(p_desc) LIKE '%' || financas.normalizar(r.padrao) || '%'
           WHEN 'comeca'  THEN financas.normalizar(p_desc) LIKE financas.normalizar(r.padrao) || '%'
           WHEN 'termina' THEN financas.normalizar(p_desc) LIKE '%' || financas.normalizar(r.padrao)
           WHEN 'igual'   THEN financas.normalizar(p_desc) = financas.normalizar(r.padrao)
           WHEN 'regex'   THEN p_desc ~* r.padrao END)
     AND (r.valor_min IS NULL OR abs(p_valor) >= r.valor_min)
     AND (r.valor_max IS NULL OR abs(p_valor) <= r.valor_max)
     AND (r.conta_financeira_id IS NULL OR r.conta_financeira_id = p_conta_fin);
$$;

-- Regra vencedora para uma transação (menor prioridade; empate → mais antiga)
CREATE OR REPLACE FUNCTION financas.regra_vencedora(p_familia uuid, p_desc text, p_valor numeric, p_conta_fin uuid)
RETURNS uuid LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT r.id FROM financas.regras r
   WHERE r.familia_id = p_familia AND financas.regra_casa(r, p_desc, coalesce(p_valor,0), p_conta_fin)
   ORDER BY r.prioridade, r.created_at, r.id LIMIT 1;
$$;

-- Sugestão: 1º regra (prioridade), 2º aprendizado do histórico
-- (frequência da contrapartida para a mesma descrição normalizada; correções
--  manuais — reclassificações — pesam 3×, lançamentos recentes pesam mais).
CREATE OR REPLACE FUNCTION financas.sugerir_conta(p_familia uuid, p_desc text, p_valor numeric DEFAULT NULL,
                                                  p_conta_fin uuid DEFAULT NULL)
RETURNS TABLE (conta_id uuid, origem text, regra_id uuid, confianca numeric, renomear_para text)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE r financas.regras; v_norm text := financas.normalizar(p_desc);
BEGIN
  FOR r IN SELECT * FROM financas.regras WHERE familia_id = p_familia AND ativo ORDER BY prioridade, created_at LOOP
    IF financas.regra_casa(r, p_desc, coalesce(p_valor,0), p_conta_fin) THEN
      conta_id := r.conta_destino_id; origem := 'regra'; regra_id := r.id; confianca := 1;
      renomear_para := r.renomear_para; RETURN NEXT; RETURN;
    END IF;
  END LOOP;

  RETURN QUERY
  WITH hist AS (
    SELECT p.conta_id,
           (1.0 + CASE WHEN EXISTS (SELECT 1 FROM financas.reclassificacoes rc WHERE rc.partida_id = p.id) THEN 2 ELSE 0 END)
           * exp(-(financas.hoje() - l.data_competencia) / 365.0) AS peso
      FROM financas.lancamentos l
      JOIN financas.partidas p ON p.lancamento_id = l.id
      JOIN financas.contas c ON c.id = p.conta_id
     WHERE l.familia_id = p_familia AND NOT l.estornado AND l.tipo IN ('normal','compra_cartao')
       AND c.subtipo NOT IN ('disponivel','cartao','valores_receber','contas_pagar')
       AND financas.normalizar(l.descricao) = v_norm AND v_norm <> ''
  ), agg AS (
    SELECT h.conta_id, sum(h.peso) AS peso, sum(sum(h.peso)) OVER () AS total FROM hist h GROUP BY h.conta_id
  )
  SELECT a.conta_id, 'historico'::text, NULL::uuid, round(a.peso / a.total, 2), NULL::text
    FROM agg a ORDER BY a.peso DESC LIMIT 1;
END $$;

-- Partida "de categoria" de um lançamento: a única fora de disponível/cartão/transitórias
CREATE OR REPLACE FUNCTION financas.partida_categoria(p_lancamento uuid)
RETURNS uuid LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT CASE WHEN count(*) = 1 THEN min(p.id::text)::uuid END
    FROM financas.partidas p JOIN financas.contas c ON c.id = p.conta_id
   WHERE p.lancamento_id = p_lancamento
     AND c.subtipo NOT IN ('disponivel','cartao','valores_receber','contas_pagar');
$$;

-- Edição em massa por lançamento
CREATE OR REPLACE FUNCTION financas.reclassificar_lancamentos(p_lancamentos uuid[], p_conta_nova uuid,
                                                             p_motivo text DEFAULT NULL, p_origem text DEFAULT 'massa')
RETURNS int LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_partidas uuid[]; v_sem int;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT array_agg(financas.partida_categoria(x)) FILTER (WHERE financas.partida_categoria(x) IS NOT NULL),
         count(*) FILTER (WHERE financas.partida_categoria(x) IS NULL)
    INTO v_partidas, v_sem FROM unnest(p_lancamentos) x;
  IF v_sem > 0 THEN
    RAISE NOTICE '% lançamento(s) com mais de uma partida de categoria foram ignorados (reclassifique por partida)', v_sem;
  END IF;
  IF v_partidas IS NULL THEN RETURN 0; END IF;
  RETURN financas.reclassificar(v_partidas, p_conta_nova, p_motivo, p_origem);
END $$;

-- Aplica regra; retroativa opcional (desde p_desde). Log em reclassificacoes.
CREATE OR REPLACE FUNCTION financas.aplicar_regra(p_regra uuid, p_retroativo boolean DEFAULT false, p_desde date DEFAULT NULL)
RETURNS int LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE r financas.regras; v_ids uuid[]; v_n int := 0;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT * INTO r FROM financas.regras WHERE id = p_regra;
  IF NOT FOUND THEN RAISE EXCEPTION 'Regra não encontrada'; END IF;
  IF NOT p_retroativo THEN RETURN 0; END IF;
  SELECT array_agg(pc) INTO v_ids FROM (
    SELECT financas.partida_categoria(l.id) AS pc, l.*
      FROM financas.lancamentos l
     WHERE l.familia_id = r.familia_id AND NOT l.estornado AND l.tipo IN ('normal','compra_cartao')
       AND (p_desde IS NULL OR l.data_competencia >= p_desde)
  ) x
  JOIN financas.partidas p ON p.id = x.pc
  WHERE x.pc IS NOT NULL AND p.conta_id <> r.conta_destino_id
    -- respeita a prioridade: só reclassifica se ESTA regra é a vencedora
    AND financas.regra_vencedora(r.familia_id, x.descricao, p.debito + p.credito,
          coalesce(x.conta_origem_id, (SELECT p2.conta_id FROM financas.partidas p2 JOIN financas.contas c2 ON c2.id = p2.conta_id
                                         WHERE p2.lancamento_id = x.id AND c2.subtipo IN ('disponivel','cartao') LIMIT 1))) = r.id;
  IF v_ids IS NOT NULL THEN
    v_n := financas.reclassificar(v_ids, r.conta_destino_id, 'Aplicação retroativa da regra "' || r.nome || '"', 'regra:' || r.id);
    UPDATE financas.regras SET vezes_aplicada = vezes_aplicada + v_n WHERE id = r.id;
  END IF;
  RETURN v_n;
END $$;

-- ---------------------------------------------------------------------------
-- Importação OFX/CSV (parse no front; staging + deduplicação no banco)
-- ---------------------------------------------------------------------------
CREATE TABLE financas.importacoes (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id   uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  conta_id     uuid NOT NULL REFERENCES financas.contas(id),  -- disponível ou cartão do extrato
  arquivo      text,
  formato      text NOT NULL CHECK (formato IN ('ofx','csv')),
  total        int NOT NULL DEFAULT 0,
  novas        int NOT NULL DEFAULT 0,
  duplicadas   int NOT NULL DEFAULT 0,
  status       text NOT NULL DEFAULT 'revisao' CHECK (status IN ('revisao','concluida','cancelada')),
  criado_por   uuid DEFAULT auth.uid(),
  created_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE financas.importacao_itens (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  importacao_id    uuid NOT NULL REFERENCES financas.importacoes(id) ON DELETE CASCADE,
  familia_id       uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  conta_id         uuid NOT NULL REFERENCES financas.contas(id),
  data             date NOT NULL,
  valor            numeric(14,2) NOT NULL CHECK (valor <> 0),   -- + entrada / crédito; − saída / compra
  descricao        text NOT NULL,
  id_externo       text NOT NULL,          -- FITID (OFX) ou hash (CSV)
  conta_sugerida_id uuid REFERENCES financas.contas(id),
  origem_sugestao  text,
  confianca        numeric,
  status           text NOT NULL DEFAULT 'pendente' CHECK (status IN ('pendente','duplicada','importada','ignorada')),
  lancamento_id    uuid REFERENCES financas.lancamentos(id)
);
CREATE INDEX ON financas.importacao_itens(importacao_id);

ALTER TABLE financas.regras           ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.importacoes      ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.importacao_itens ENABLE ROW LEVEL SECURITY;
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['regras','importacoes','importacao_itens'] LOOP
    EXECUTE format('CREATE POLICY %1$s_sel ON financas.%1$s FOR SELECT TO authenticated USING (financas.eh_membro(familia_id))', t);
    EXECUTE format('CREATE POLICY %1$s_ins ON financas.%1$s FOR INSERT TO authenticated WITH CHECK (financas.pode_editar(familia_id))', t);
    EXECUTE format('CREATE POLICY %1$s_upd ON financas.%1$s FOR UPDATE TO authenticated USING (financas.pode_editar(familia_id))', t);
    EXECUTE format('CREATE POLICY %1$s_del ON financas.%1$s FOR DELETE TO authenticated USING (financas.pode_editar(familia_id))', t);
  END LOOP;
END $$;
GRANT SELECT, INSERT, UPDATE, DELETE ON financas.regras, financas.importacoes, financas.importacao_itens TO authenticated;

-- Hash de deduplicação para CSV (sem FITID): conta|data|valor|descrição normalizada|ordinal
-- O ordinal distingue duas compras idênticas no mesmo dia dentro do mesmo arquivo.
CREATE OR REPLACE FUNCTION financas.hash_transacao(p_conta uuid, p_data date, p_valor numeric, p_desc text, p_ordinal int)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT 'h:' || md5(p_conta::text || '|' || p_data::text || '|' || to_char(p_valor, 'FM999999999990.00') || '|'
                     || financas.normalizar(p_desc) || '|' || p_ordinal::text);
$$;

-- p_linhas: [{data:"AAAA-MM-DD", valor: -123.45, descricao:"...", fitid?:"..."}]
-- Rejeita o lote inteiro se alguma linha for inválida (mensagem indica a linha).
CREATE OR REPLACE FUNCTION financas.importar_extrato(p_familia uuid, p_conta uuid, p_formato text,
                                                    p_arquivo text, p_linhas jsonb)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_imp uuid; e jsonb; i int := 0; v_data date; v_valor numeric; v_desc text; v_ext text;
        v_ord int; v_dup boolean; s record; v_sub financas.subtipo_conta;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT subtipo INTO v_sub FROM financas.contas WHERE id = p_conta AND familia_id = p_familia;
  IF v_sub IS NULL OR v_sub NOT IN ('disponivel','cartao') THEN
    RAISE EXCEPTION 'Importe para uma conta disponível ou de cartão';
  END IF;
  IF jsonb_typeof(p_linhas) <> 'array' OR jsonb_array_length(p_linhas) = 0 THEN
    RAISE EXCEPTION 'Arquivo sem transações';
  END IF;
  INSERT INTO financas.importacoes (familia_id, conta_id, arquivo, formato, total)
  VALUES (p_familia, p_conta, p_arquivo, p_formato, jsonb_array_length(p_linhas)) RETURNING id INTO v_imp;

  FOR e IN SELECT * FROM jsonb_array_elements(p_linhas) LOOP
    i := i + 1;
    BEGIN
      v_data  := (e->>'data')::date;
      v_valor := (e->>'valor')::numeric;
      v_desc  := nullif(trim(e->>'descricao'), '');
    EXCEPTION WHEN others THEN
      RAISE EXCEPTION 'Linha %: data ou valor inválido (%)', i, e;
    END;
    IF v_data IS NULL OR v_valor IS NULL OR v_valor = 0 OR v_desc IS NULL THEN
      RAISE EXCEPTION 'Linha %: data, valor (≠ 0) e descrição são obrigatórios', i;
    END IF;
    IF nullif(e->>'fitid','') IS NOT NULL THEN
      v_ext := 'f:' || (e->>'fitid');
    ELSE
      SELECT count(*) + 1 INTO v_ord FROM financas.importacao_itens
       WHERE importacao_id = v_imp AND data = v_data AND valor = v_valor
         AND financas.normalizar(descricao) = financas.normalizar(v_desc);
      v_ext := financas.hash_transacao(p_conta, v_data, v_valor, v_desc, v_ord);
    END IF;
    v_dup := EXISTS (SELECT 1 FROM financas.lancamentos WHERE familia_id = p_familia AND conta_origem_id = p_conta AND id_externo = v_ext)
          OR EXISTS (SELECT 1 FROM financas.importacao_itens ii JOIN financas.importacoes im ON im.id = ii.importacao_id
                      WHERE ii.familia_id = p_familia AND ii.conta_id = p_conta AND ii.id_externo = v_ext
                        AND ii.status IN ('pendente','importada') AND im.status <> 'cancelada');
    SELECT * INTO s FROM financas.sugerir_conta(p_familia, v_desc, v_valor, p_conta);
    INSERT INTO financas.importacao_itens (importacao_id, familia_id, conta_id, data, valor, descricao, id_externo,
                                           conta_sugerida_id, origem_sugestao, confianca, status)
    VALUES (v_imp, p_familia, p_conta, v_data, v_valor, coalesce(s.renomear_para, v_desc), v_ext,
            s.conta_id, s.origem, s.confianca, CASE WHEN v_dup THEN 'duplicada' ELSE 'pendente' END);
  END LOOP;

  UPDATE financas.importacoes SET
    novas = (SELECT count(*) FROM financas.importacao_itens WHERE importacao_id = v_imp AND status = 'pendente'),
    duplicadas = (SELECT count(*) FROM financas.importacao_itens WHERE importacao_id = v_imp AND status = 'duplicada')
   WHERE id = v_imp;
  RETURN v_imp;
END $$;

-- Confirma itens pendentes. p_ajustes: [{id, conta_id?, ignorar?}] (revisão do usuário).
-- Extrato bancário: +valor ⇒ D banco / C categoria; −valor ⇒ D categoria / C banco;
--   se a categoria escolhida é uma conta de cartão ⇒ pagamento da fatura em aberto.
-- Extrato de cartão: −valor ⇒ compra à vista; +valor ⇒ crédito/estorno na fatura.
CREATE OR REPLACE FUNCTION financas.confirmar_importacao(p_importacao uuid, p_ajustes jsonb DEFAULT '[]')
RETURNS int LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE im financas.importacoes; it financas.importacao_itens; v_conta uuid; v_dest financas.contas;
        v_fin financas.contas; v_l uuid; v_n int := 0; v_aj jsonb; v_cartao uuid; v_fat uuid; v_cart_dest uuid;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT * INTO im FROM financas.importacoes WHERE id = p_importacao FOR UPDATE;
  IF im.status <> 'revisao' THEN RAISE EXCEPTION 'Importação já %', im.status; END IF;
  SELECT * INTO v_fin FROM financas.contas WHERE id = im.conta_id;

  FOR it IN SELECT * FROM financas.importacao_itens WHERE importacao_id = p_importacao AND status = 'pendente' ORDER BY data LOOP
    SELECT e INTO v_aj FROM jsonb_array_elements(p_ajustes) e WHERE (e->>'id')::uuid = it.id;
    IF coalesce((v_aj->>'ignorar')::boolean, false) THEN
      UPDATE financas.importacao_itens SET status = 'ignorada' WHERE id = it.id; CONTINUE;
    END IF;
    v_conta := coalesce(nullif(v_aj->>'conta_id','')::uuid, it.conta_sugerida_id,
                        (SELECT id FROM financas.contas WHERE familia_id = im.familia_id AND codigo = '5.12.1.01'));
    SELECT * INTO v_dest FROM financas.contas WHERE id = v_conta;

    IF v_fin.subtipo = 'cartao' THEN
      SELECT id INTO v_cartao FROM financas.cartoes WHERE conta_id = v_fin.id;
      IF it.valor < 0 THEN
        v_l := financas.compra_cartao(v_cartao, it.data, it.descricao, -it.valor, v_conta, 1, it.id_externo);
      ELSE
        v_fat := financas.fatura_da_compra(v_cartao, it.data, 0);
        INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao, fatura_id, id_externo, conta_origem_id)
        VALUES (im.familia_id, 'encargo_cartao', it.data, (SELECT data_vencimento FROM financas.faturas WHERE id = v_fat),
                it.descricao || ' (crédito na fatura)', v_fat, it.id_externo, v_fin.id) RETURNING id INTO v_l;
        INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
        VALUES (v_l, im.familia_id, v_fin.id, it.valor, 0), (v_l, im.familia_id, v_conta, 0, it.valor);
      END IF;
    ELSIF v_dest.subtipo = 'cartao' AND it.valor < 0 THEN
      SELECT id INTO v_cart_dest FROM financas.cartoes WHERE conta_id = v_dest.id;
      SELECT f.id INTO v_fat FROM financas.v_faturas_base f
       WHERE f.cartao_id = v_cart_dest AND f.saldo_aberto > 0
       ORDER BY abs(f.data_vencimento - it.data) LIMIT 1;
      IF v_fat IS NULL THEN v_fat := financas.fatura_da_compra(v_cart_dest, it.data - 10, 0); END IF;
      v_l := financas.pagar_fatura(v_fat, -it.valor, it.data, v_fin.id);
      UPDATE financas.lancamentos SET descricao = it.descricao WHERE id = v_l;
    ELSE
      v_l := financas.registrar(jsonb_build_object(
        'familia_id', im.familia_id, 'data_competencia', it.data, 'descricao', it.descricao,
        'id_externo', it.id_externo, 'conta_origem_id', v_fin.id,
        'partidas', CASE WHEN it.valor > 0
          THEN jsonb_build_array(jsonb_build_object('conta_id', v_fin.id, 'debito', it.valor),
                                 jsonb_build_object('conta_id', v_conta, 'credito', it.valor))
          ELSE jsonb_build_array(jsonb_build_object('conta_id', v_conta, 'debito', -it.valor),
                                 jsonb_build_object('conta_id', v_fin.id, 'credito', -it.valor)) END));
    END IF;
    UPDATE financas.importacao_itens SET status = 'importada', lancamento_id = v_l, conta_sugerida_id = v_conta WHERE id = it.id;
    v_n := v_n + 1;
  END LOOP;
  UPDATE financas.importacoes SET status = 'concluida' WHERE id = p_importacao;
  RETURN v_n;
END $$;

-- ---------------------------------------------------------------------------
-- Orçamento (previsto manual por categoria de caixa) e realizado × orçado
-- valor assinado: + entrada prevista, − saída prevista
-- ---------------------------------------------------------------------------
CREATE TABLE financas.orcamentos (
  familia_id   uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  mes          date NOT NULL CHECK (mes = date_trunc('month', mes)::date),
  categoria_id uuid NOT NULL REFERENCES financas.categorias(id),
  valor        numeric(14,2) NOT NULL,
  PRIMARY KEY (familia_id, mes, categoria_id)
);
ALTER TABLE financas.orcamentos ENABLE ROW LEVEL SECURITY;
CREATE POLICY orc_sel ON financas.orcamentos FOR SELECT TO authenticated USING (financas.eh_membro(familia_id));
CREATE POLICY orc_all ON financas.orcamentos FOR ALL TO authenticated USING (financas.pode_editar(familia_id)) WITH CHECK (financas.pode_editar(familia_id));
GRANT SELECT, INSERT, UPDATE, DELETE ON financas.orcamentos TO authenticated;

CREATE OR REPLACE FUNCTION financas.realizado_x_orcado(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (mes date, categoria_id uuid, categoria text, realizado numeric, compromissos numeric, orcado numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH d AS (
    SELECT mes, categoria_id,
           sum(valor) FILTER (WHERE natureza = 'realizado') AS realizado,
           sum(valor) FILTER (WHERE natureza = 'previsto')  AS compromissos
      FROM financas.fluxo_caixa_detalhe(p_familia, p_inicio, p_fim) GROUP BY 1, 2
  ), o AS (
    SELECT mes, categoria_id, valor FROM financas.orcamentos
     WHERE familia_id = p_familia AND mes BETWEEN date_trunc('month', p_inicio) AND p_fim
  )
  SELECT coalesce(d.mes, o.mes), coalesce(d.categoria_id, o.categoria_id), k.nome,
         round(coalesce(d.realizado,0),2), round(coalesce(d.compromissos,0),2), coalesce(o.valor,0)
    FROM d FULL JOIN o ON o.mes = d.mes AND o.categoria_id = d.categoria_id
    LEFT JOIN financas.categorias k ON k.id = coalesce(d.categoria_id, o.categoria_id)
   ORDER BY 1, 3;
$$;

-- ---------------------------------------------------------------------------
-- Tela Início: saldo, PL, faturas abertas, alertas
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.inicio(p_familia uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH b AS (SELECT * FROM financas.balanco(p_familia, financas.hoje())),
  fat AS (
    SELECT DISTINCT ON (f.cartao_id) f.cartao_id, f.cartao_nome, f.id, f.referencia, f.data_fechamento,
           f.data_vencimento, f.total_fatura, f.saldo_aberto, f.situacao, f.limite
      FROM financas.v_faturas f
     WHERE f.familia_id = p_familia AND f.data_vencimento >= financas.hoje() AND NOT f.rolado
     ORDER BY f.cartao_id, f.referencia
  ),
  alertas AS (
    SELECT 'fatura_vencendo' AS tipo, 'alta' AS nivel,
           format('Fatura %s vence em %s: R$ %s', cartao_nome, to_char(data_vencimento,'DD/MM'), to_char(saldo_aberto,'FM999G999G990D00')) AS msg
      FROM financas.v_faturas
     WHERE familia_id = p_familia AND saldo_aberto > 0 AND NOT rolado
       AND data_vencimento BETWEEN financas.hoje() AND financas.hoje() + 7
    UNION ALL
    SELECT 'fatura_vencida', 'critica', format('Fatura %s vencida em %s com R$ %s em aberto', cartao_nome,
           to_char(data_vencimento,'DD/MM/YYYY'), to_char(saldo_aberto,'FM999G999G990D00'))
      FROM financas.v_faturas WHERE familia_id = p_familia AND situacao IN ('vencida','rolada_rotativo') AND saldo_aberto + total_fatura > 0
       AND data_vencimento < financas.hoje() AND (situacao = 'vencida' OR rolado)
    UNION ALL
    SELECT 'limite', 'media', format('Cartão %s com %s%% do limite usado', c.nome,
           round(100 * s.saldo / nullif(c.limite,0)))
      FROM financas.cartoes c JOIN financas.saldos(p_familia, financas.hoje()) s ON s.conta_id = c.conta_id
     WHERE c.familia_id = p_familia AND c.limite > 0 AND s.saldo / c.limite >= 0.8
    UNION ALL
    SELECT 'importacao', 'media', format('%s transação(ões) importada(s) aguardando revisão', count(*))
      FROM financas.importacao_itens WHERE familia_id = p_familia AND status = 'pendente' HAVING count(*) > 0
    UNION ALL
    SELECT 'nao_classificado', 'baixa', format('%s lançamento(s) em "Não classificado"', count(DISTINCT p.lancamento_id))
      FROM financas.partidas p JOIN financas.contas c ON c.id = p.conta_id
     WHERE p.familia_id = p_familia AND c.codigo = '5.12.1.01' HAVING count(*) > 0
    UNION ALL
    SELECT 'caixa_projetado', 'alta', format('Disponível projetado fica negativo até %s (R$ %s)',
           to_char(financas.hoje() + 30, 'DD/MM'), to_char(proj, 'FM999G999G990D00'))
      FROM (SELECT financas.saldo_disponivel(p_familia, financas.hoje())
                   + coalesce((SELECT sum(valor) FROM financas.fluxo_caixa_detalhe(p_familia, financas.hoje(), financas.hoje() + 30)
                                WHERE natureza = 'previsto'), 0) AS proj) x
     WHERE proj < 0
  )
  SELECT jsonb_build_object(
    'data', financas.hoje(),
    'saldo_disponivel', financas.saldo_disponivel(p_familia, financas.hoje()),
    'ativo', (SELECT valor FROM b WHERE codigo = 'T.A'),
    'passivo', (SELECT valor FROM b WHERE codigo = 'T.P'),
    'patrimonio_liquido', (SELECT valor FROM b WHERE codigo = 'T.PL'),
    'faturas_abertas', coalesce((SELECT jsonb_agg(to_jsonb(fat) ORDER BY data_vencimento) FROM fat), '[]'),
    'alertas', coalesce((SELECT jsonb_agg(to_jsonb(alertas)) FROM alertas), '[]'));
$$;

GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA financas TO authenticated;
REVOKE EXECUTE ON FUNCTION financas.upsert_cdi(jsonb) FROM authenticated;
REVOKE EXECUTE ON FUNCTION financas.carregar_plano_padrao(uuid) FROM authenticated;
