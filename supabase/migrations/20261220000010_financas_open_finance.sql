-- =============================================================================
-- 0010 — Open Finance (Belvo/Nubank) e importação automática
--
-- • config_familia: data de início do app e documentos (CPF/CNPJ) próprios
-- • contas_externas: vínculo conta Open Finance → conta/cartão do plano
-- • transacoes_externas: transações brutas (dedup por transaction_id) + status
-- • mapa_categoria_externa: categoria/subcategoria do provedor → conta
-- • sincronizar_open_finance(): processa um lote de transações de UMA conta
--     - cartão: agrupa parcelas (Nubank envia todas, inclusive futuras) numa
--       única compra; compras anteriores à data de início viram saldo de
--       abertura só com as parcelas em faturas ≥ mês de início
--     - pagamento de fatura: lado do cartão é a fonte; lado da conta vira espelho
--     - conta: saldo de abertura calculado = saldo atual − movimentos ≥ início
-- • lancamentos.revisado / origem_externa; marcar_revisado()
-- • reclassificar(): "Não classificado" pode ir para receita/despesa/ativo;
--   ativo↔ativo entre investimentos, valores a receber e bens
-- • sugerir_conta(): aprende só de lançamentos revisados e nunca de "Não classificado"
--
-- DOWN (reverte só o que esta migration criou; dados importados são perdidos):
--   DROP FUNCTION financas.sincronizar_open_finance(uuid,text,text,numeric,jsonb,date);
--   DROP FUNCTION financas._of_compra(uuid,text,uuid,text,date);
--   DROP FUNCTION financas._of_categorizar(uuid,text,numeric,uuid,text,text,boolean);
--   DROP FUNCTION financas._of_pagamento(uuid,uuid,numeric,date,text);
--   DROP FUNCTION financas.grupo_externo(jsonb,text);
--   DROP FUNCTION financas.fatura_por_referencia(uuid,date);
--   DROP FUNCTION financas.conta_codigo(uuid,text);
--   DROP FUNCTION financas.configurar_familia(uuid,date,text[]);
--   DROP FUNCTION financas.vincular_conta_externa(uuid,text,text,uuid,uuid);
--   DROP FUNCTION financas.marcar_revisado(uuid[],boolean);
--   DROP FUNCTION financas.semear_mapa_categorias(uuid,text);
--   DROP TABLE financas.transacoes_externas, financas.contas_externas,
--              financas.mapa_categoria_externa, financas.config_familia;
--   ALTER TABLE financas.lancamentos DROP COLUMN revisado, DROP COLUMN origem_externa;
--     (antes: recriar v_razao sem as colunas novas, como em 0003)
--   Reaplicar reclassificar() de 0002, sugerir_conta() e inicio() de 0006.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Colunas novas em lançamentos
-- ---------------------------------------------------------------------------
ALTER TABLE financas.lancamentos ADD COLUMN revisado boolean NOT NULL DEFAULT true;
ALTER TABLE financas.lancamentos ADD COLUMN origem_externa text;
CREATE INDEX lancamentos_nao_revisados ON financas.lancamentos(familia_id) WHERE NOT revisado;
CREATE INDEX lancamentos_id_externo ON financas.lancamentos(familia_id, id_externo);

-- v_razao ganha revisado e origem_externa (colunas no fim: CREATE OR REPLACE permitido)
CREATE OR REPLACE VIEW financas.v_razao WITH (security_invoker = true) AS
SELECT p.id AS partida_id, p.familia_id, p.conta_id, c.codigo, c.nome AS conta_nome,
       l.id AS lancamento_id, l.numero, l.tipo, l.data_competencia, l.data_pagamento,
       l.descricao, p.historico, p.debito, p.credito, l.estornado, l.estorno_de, l.fatura_id,
       sum(CASE WHEN c.natureza = 'D' THEN p.debito - p.credito ELSE p.credito - p.debito END)
         OVER (PARTITION BY p.conta_id ORDER BY l.data_competencia, l.numero, p.id) AS saldo_acumulado,
       l.revisado, l.origem_externa
  FROM financas.partidas p
  JOIN financas.lancamentos l ON l.id = p.lancamento_id
  JOIN financas.contas c ON c.id = p.conta_id;

-- ---------------------------------------------------------------------------
-- Tabelas
-- ---------------------------------------------------------------------------
CREATE TABLE financas.config_familia (
  familia_id          uuid PRIMARY KEY REFERENCES financas.familias(id) ON DELETE CASCADE,
  data_inicio         date,
  documentos_proprios text[] NOT NULL DEFAULT '{}',   -- CPF/CNPJ sem máscara: Pix entre contas próprias
  updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE financas.contas_externas (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id        uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  fonte             text NOT NULL,                       -- 'belvo'
  conta_externa_id  text NOT NULL,                       -- account_id do provedor
  conta_id          uuid NOT NULL REFERENCES financas.contas(id),
  cartao_id         uuid REFERENCES financas.cartoes(id),
  descricao         text,
  abertura_lancamento_id uuid REFERENCES financas.lancamentos(id),
  abertura_feita    boolean NOT NULL DEFAULT false,
  ultimo_saldo      numeric(14,2),
  ultima_sync       timestamptz,
  UNIQUE (familia_id, fonte, conta_externa_id)
);

CREATE TABLE financas.transacoes_externas (
  familia_id        uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  fonte             text NOT NULL,
  transacao_id      text NOT NULL,
  conta_externa_id  text NOT NULL,
  data              date NOT NULL,
  valor             numeric(14,2) NOT NULL,              -- + entrada / crédito; − saída / compra
  descricao         text NOT NULL,
  grupo             text NOT NULL,                       -- compra parcelada: hash comum às parcelas
  dados             jsonb NOT NULL,
  status            text NOT NULL DEFAULT 'pendente'
                    CHECK (status IN ('pendente','lancada','espelho','anterior','ignorada','erro')),
  lancamento_id     uuid REFERENCES financas.lancamentos(id),
  erro              text,
  recebida_em       timestamptz NOT NULL DEFAULT now(),
  processada_em     timestamptz,
  PRIMARY KEY (familia_id, fonte, transacao_id)
);
CREATE INDEX ON financas.transacoes_externas(familia_id, fonte, conta_externa_id, status);
CREATE INDEX ON financas.transacoes_externas(familia_id, grupo);

CREATE TABLE financas.mapa_categoria_externa (
  familia_id   uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  fonte        text NOT NULL,
  categoria    text NOT NULL,
  subcategoria text NOT NULL DEFAULT '',
  conta_id     uuid NOT NULL REFERENCES financas.contas(id),
  PRIMARY KEY (familia_id, fonte, categoria, subcategoria)
);

ALTER TABLE financas.config_familia         ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.contas_externas        ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.transacoes_externas    ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.mapa_categoria_externa ENABLE ROW LEVEL SECURITY;
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['config_familia','contas_externas','transacoes_externas','mapa_categoria_externa'] LOOP
    EXECUTE format('CREATE POLICY %1$s_sel ON financas.%1$s FOR SELECT TO authenticated USING (financas.eh_membro(familia_id))', t);
  END LOOP;
END $$;
-- Editáveis pelo app (membro com escrita): configuração (via configurar_familia) e mapa de categorias
CREATE POLICY config_familia_ins ON financas.config_familia FOR INSERT TO authenticated
  WITH CHECK (financas.pode_editar(familia_id));
CREATE POLICY config_familia_upd ON financas.config_familia FOR UPDATE TO authenticated
  USING (financas.pode_editar(familia_id)) WITH CHECK (financas.pode_editar(familia_id));
CREATE POLICY mapa_categoria_externa_all ON financas.mapa_categoria_externa FOR ALL TO authenticated
  USING (financas.pode_editar(familia_id)) WITH CHECK (financas.pode_editar(familia_id));
GRANT SELECT, INSERT, UPDATE ON financas.config_familia TO authenticated;
GRANT SELECT ON financas.contas_externas, financas.transacoes_externas TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON financas.mapa_categoria_externa TO authenticated;

-- ---------------------------------------------------------------------------
-- Auxiliares
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.conta_codigo(p_familia uuid, p_codigo text)
RETURNS uuid LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT id FROM financas.contas WHERE familia_id = p_familia AND codigo = p_codigo;
$$;

-- Fatura pela referência (mês de vencimento) informada pelo provedor
CREATE OR REPLACE FUNCTION financas.fatura_por_referencia(p_cartao uuid, p_ref date)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE c financas.cartoes; v_ref date := date_trunc('month', p_ref)::date; v_venc date; v_fech date; v_id uuid;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);
  SELECT * INTO c FROM financas.cartoes WHERE id = p_cartao;
  IF NOT FOUND THEN RAISE EXCEPTION 'Cartão não encontrado'; END IF;
  SELECT id INTO v_id FROM financas.faturas WHERE cartao_id = p_cartao AND referencia = v_ref;
  IF v_id IS NOT NULL THEN RETURN v_id; END IF;
  v_venc := financas.dia_no_mes(v_ref, c.dia_vencimento);
  v_fech := financas.dia_no_mes(v_ref, c.dia_fechamento);
  IF v_fech >= v_venc THEN
    v_fech := financas.dia_no_mes((v_ref - interval '1 month')::date, c.dia_fechamento);
  END IF;
  INSERT INTO financas.faturas (familia_id, cartao_id, referencia, data_fechamento, data_vencimento)
  VALUES (c.familia_id, p_cartao, v_ref, v_fech, v_venc) RETURNING id INTO v_id;
  RETURN v_id;
END $$;

-- Chave que une as parcelas de uma mesma compra (todas têm o mesmo transacted_at)
CREATE OR REPLACE FUNCTION financas.grupo_externo(e jsonb, p_conta_externa text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT CASE
    WHEN coalesce((e->'credit_card_data'->>'number_of_installments')::int, 1) > 1 THEN
      'p:' || md5(concat_ws('|', p_conta_externa, e->'credit_card_data'->>'card_number', e->>'transacted_at',
                            lower(trim(regexp_replace(e->>'description', '\s*\d{1,2}/\d{1,2}\s*$', ''))),
                            e->'credit_card_data'->>'number_of_installments'))
    ELSE 't:' || (e->>'transaction_id')
  END;
$$;

-- Configuração da família (titular ou membro com escrita)
CREATE OR REPLACE FUNCTION financas.configurar_familia(p_familia uuid, p_data_inicio date, p_documentos text[] DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF NOT financas.pode_editar(p_familia) AND current_user IN ('authenticated','anon') THEN
    RAISE EXCEPTION 'Sem permissão para configurar esta família' USING ERRCODE = '42501';
  END IF;
  INSERT INTO financas.config_familia (familia_id, data_inicio, documentos_proprios)
  VALUES (p_familia, p_data_inicio,
          coalesce((SELECT array_agg(regexp_replace(d, '\D', '', 'g')) FROM unnest(p_documentos) d), '{}'))
  ON CONFLICT (familia_id) DO UPDATE SET
    data_inicio = EXCLUDED.data_inicio,
    documentos_proprios = CASE WHEN p_documentos IS NULL THEN financas.config_familia.documentos_proprios
                               ELSE EXCLUDED.documentos_proprios END,
    updated_at = now();
END $$;

CREATE OR REPLACE FUNCTION financas.vincular_conta_externa(p_familia uuid, p_fonte text, p_conta_externa text,
                                                          p_conta uuid, p_cartao uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_id uuid; v_sub financas.subtipo_conta;
BEGIN
  SELECT subtipo INTO v_sub FROM financas.contas WHERE id = p_conta AND familia_id = p_familia;
  IF v_sub IS NULL OR v_sub NOT IN ('disponivel','cartao') THEN
    RAISE EXCEPTION 'Vincule a uma conta disponível ou de cartão da família';
  END IF;
  IF v_sub = 'cartao' AND NOT EXISTS (SELECT 1 FROM financas.cartoes WHERE id = p_cartao AND conta_id = p_conta) THEN
    RAISE EXCEPTION 'Informe o cartão correspondente à conta de cartão';
  END IF;
  INSERT INTO financas.contas_externas (familia_id, fonte, conta_externa_id, conta_id, cartao_id)
  VALUES (p_familia, p_fonte, p_conta_externa, p_conta, CASE WHEN v_sub = 'cartao' THEN p_cartao END)
  ON CONFLICT (familia_id, fonte, conta_externa_id) DO UPDATE SET conta_id = EXCLUDED.conta_id, cartao_id = EXCLUDED.cartao_id
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

-- Mapa padrão Belvo → plano padrão (só o que é confiável; o resto cai em "Não classificado")
CREATE OR REPLACE FUNCTION financas.semear_mapa_categorias(p_familia uuid, p_fonte text DEFAULT 'belvo')
RETURNS void LANGUAGE sql SET search_path = '' AS $$
  INSERT INTO financas.mapa_categoria_externa (familia_id, fonte, categoria, subcategoria, conta_id)
  SELECT p_familia, p_fonte, m.cat, m.sub, c.id
    FROM (VALUES
      ('Food & Groceries','Groceries','5.02.1.01'),
      ('Food & Groceries','Restaurants','5.02.2.01'),
      ('Food & Groceries','Delivery','5.02.2.02'),
      ('Food & Groceries','Coffee Shops','5.02.2.03'),
      ('Home & Life','Pharmacies','5.04.3.01'),
      ('Home & Life','Education','5.05.1.01'),
      ('Insurance','Health & Life Insurance','5.11.1.01'),
      ('Insurance','Home Insurance','5.11.1.02'),
      ('Insurance','Vehicle Insurance','5.03.1.03'),
      ('Online Platforms & Leisure','Other','5.06.1.02'),
      ('Online Platforms & Leisure','Streaming','5.06.1.02'),
      ('Transport & Travel','Parking & Tolls','5.03.1.05'),
      ('Transport & Travel','Gas Stations','5.03.1.01'),
      ('Transport & Travel','Ride Hailing','5.03.2.01'),
      ('Transport & Travel','Airlines','5.06.2.01'),
      ('Transport & Travel','Hotels','5.06.2.02'),
      ('Bills & Utilities','Electricity','5.01.2.01'),
      ('Bills & Utilities','Water','5.01.2.02'),
      ('Bills & Utilities','Internet & TV','5.01.2.04'),
      ('Bills & Utilities','Mobile Phone','5.01.2.05'),
      ('Investments & Savings','Savings','1.1.2.01'),
      ('Investments & Savings','Fixed Income','1.2.1.01'),
      ('Investments & Savings','','1.1.2.01')
    ) m(cat, sub, cod)
    JOIN financas.contas c ON c.familia_id = p_familia AND c.codigo = m.cod
  ON CONFLICT DO NOTHING;
$$;

-- Categoria para um item externo: regra > histórico (≥ 60%) > mapa do provedor > "Não classificado"
CREATE OR REPLACE FUNCTION financas._of_categorizar(p_familia uuid, p_desc text, p_valor numeric, p_conta_fin uuid,
                                                   p_categoria text, p_subcategoria text, p_usar_mapa boolean,
                                                   OUT conta_id uuid, OUT revisado boolean)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE s record;
BEGIN
  SELECT * INTO s FROM financas.sugerir_conta(p_familia, p_desc, p_valor, p_conta_fin) LIMIT 1;
  IF s.conta_id IS NOT NULL AND s.origem = 'regra' THEN
    conta_id := s.conta_id; revisado := true; RETURN;
  END IF;
  IF s.conta_id IS NOT NULL AND s.confianca >= 0.6 THEN
    conta_id := s.conta_id; revisado := false; RETURN;
  END IF;
  IF p_usar_mapa OR p_categoria = 'Investments & Savings' THEN
    SELECT m.conta_id INTO conta_id FROM financas.mapa_categoria_externa m
     WHERE m.familia_id = p_familia AND m.categoria = p_categoria
       AND m.subcategoria IN (coalesce(p_subcategoria,''), '')
     ORDER BY (m.subcategoria = '') LIMIT 1;
    IF conta_id IS NOT NULL THEN revisado := false; RETURN; END IF;
  END IF;
  conta_id := financas.conta_codigo(p_familia, '5.12.1.01'); revisado := false;
END $$;

-- Pagamento de fatura vindo do provedor: escolhe a fatura e evita duplicar com o outro lado
CREATE OR REPLACE FUNCTION financas._of_pagamento(p_cartao uuid, p_conta_pag uuid, p_valor numeric, p_data date, p_fonte text)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_fat uuid; v_l uuid;
BEGIN
  -- a fatura fechada mais recente com saldo (o saldo das anteriores já rola para ela)
  SELECT f.id INTO v_fat FROM financas.v_faturas_base f
   WHERE f.cartao_id = p_cartao AND f.total_fatura - f.total_pago > 0 AND f.data_fechamento <= p_data
   ORDER BY f.referencia DESC LIMIT 1;
  IF v_fat IS NULL THEN
    SELECT f.id INTO v_fat FROM financas.v_faturas_base f
     WHERE f.cartao_id = p_cartao AND f.saldo_aberto > 0 ORDER BY f.referencia LIMIT 1;
  END IF;
  IF v_fat IS NULL THEN v_fat := financas.fatura_da_compra(p_cartao, p_data, 0); END IF;
  v_l := financas.pagar_fatura(v_fat, p_valor, p_data, p_conta_pag);
  UPDATE financas.lancamentos SET origem_externa = p_fonte WHERE id = v_l;
  RETURN v_l;
END $$;

-- Uma compra (à vista ou parcelada) do cartão, a partir das transações do grupo
CREATE OR REPLACE FUNCTION financas._of_compra(p_familia uuid, p_fonte text, p_cartao uuid, p_grupo text, p_inicio date)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE c financas.cartoes; r0 financas.transacoes_externas; v_l uuid; v_n int; v_abertura boolean;
        v_mes_ini date := date_trunc('month', p_inicio)::date; v_total numeric; v_cat record; v_conta_deb uuid;
        v_rev boolean; v_desc text; v_data date; v_fat uuid; v_venc1 date; v_k int := 0; v_qtd int; p record;
        v_ref date; v_tent int;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);
  SELECT * INTO c FROM financas.cartoes WHERE id = p_cartao;

  -- já lançada (parcelas que chegaram depois): só vincula
  SELECT id INTO v_l FROM financas.lancamentos WHERE familia_id = p_familia AND id_externo = 'g:' || p_grupo;
  IF v_l IS NOT NULL THEN
    UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
     WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = p_grupo AND status IN ('pendente','erro');
    RETURN v_l;
  END IF;

  SELECT * INTO r0 FROM financas.transacoes_externas
   WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = p_grupo
   ORDER BY coalesce((dados->'credit_card_data'->>'installment_identifier')::int, 1) LIMIT 1;
  v_n := greatest(coalesce((r0.dados->'credit_card_data'->>'number_of_installments')::int, 1), 1);
  v_desc := trim(regexp_replace(r0.descricao, '\s*\d{1,2}/\d{1,2}\s*$', ''));
  SELECT min(data) INTO v_data FROM financas.transacoes_externas
   WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = p_grupo;

  -- parcelas conhecidas + extrapolação das que faltarem
  IF to_regclass('pg_temp._of_parc') IS NULL THEN
    CREATE TEMP TABLE _of_parc (numero int, valor numeric(14,2), ref date, fatura uuid) ON COMMIT DROP;
  END IF;
  TRUNCATE _of_parc;
  INSERT INTO _of_parc
  SELECT DISTINCT ON (k) k, -t.valor,
         coalesce(to_date(t.dados->'credit_card_data'->>'bill_forecast_date', 'YYYY-MM'),
                  date_trunc('month', (t.dados->'credit_card_data'->>'bill_due_date')::date)::date,
                  (SELECT referencia FROM financas.faturas WHERE id = financas.fatura_da_compra(p_cartao, t.data, 0))),
         NULL::uuid
    FROM financas.transacoes_externas t
    CROSS JOIN LATERAL (SELECT coalesce((t.dados->'credit_card_data'->>'installment_identifier')::int, 1) AS k) kk
   WHERE t.familia_id = p_familia AND t.fonte = p_fonte AND t.grupo = p_grupo AND t.valor < 0
   ORDER BY k;
  INSERT INTO _of_parc
  SELECT g, x.valor, (x.ref + make_interval(months => g - x.numero))::date, NULL::uuid
    FROM generate_series(1, v_n) g
    CROSS JOIN LATERAL (SELECT * FROM _of_parc o ORDER BY abs(o.numero - g) LIMIT 1) x
   WHERE NOT EXISTS (SELECT 1 FROM _of_parc o WHERE o.numero = g);

  v_abertura := v_data < p_inicio;
  IF v_abertura THEN
    DELETE FROM _of_parc WHERE ref < v_mes_ini;
    IF NOT EXISTS (SELECT 1 FROM _of_parc) THEN
      UPDATE financas.transacoes_externas SET status = 'anterior', erro = NULL, processada_em = now()
       WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = p_grupo AND status IN ('pendente','erro');
      RETURN NULL;
    END IF;
    v_conta_deb := financas.conta_codigo(p_familia, '3.1.1.01'); v_rev := true;
  ELSE
    SELECT * INTO v_cat FROM financas._of_categorizar(p_familia, v_desc, -(SELECT sum(valor) FROM _of_parc), c.conta_id,
                                                      r0.dados->>'category', r0.dados->>'subcategory', true);
    v_conta_deb := v_cat.conta_id; v_rev := v_cat.revisado;
  END IF;
  SELECT sum(valor), count(*) INTO v_total, v_qtd FROM _of_parc;

  -- resolve as faturas antes do lançamento (data_pagamento é imutável depois)
  FOR p IN SELECT * FROM _of_parc ORDER BY numero LOOP
    v_ref := p.ref; v_tent := 0;
    LOOP   -- fatura já paga não aceita parcela nova: vai para a próxima em aberto
      v_fat := financas.fatura_por_referencia(p_cartao, v_ref);
      EXIT WHEN NOT EXISTS (SELECT 1 FROM financas.v_faturas_base f WHERE f.id = v_fat AND f.total_pago > 0) OR v_tent > 24;
      v_ref := (v_ref + interval '1 month')::date; v_tent := v_tent + 1;
    END LOOP;
    UPDATE _of_parc SET fatura = v_fat WHERE numero = p.numero;
  END LOOP;
  SELECT f.data_vencimento INTO v_venc1 FROM _of_parc o JOIN financas.faturas f ON f.id = o.fatura
   ORDER BY o.numero LIMIT 1;

  INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao, observacao,
                                    id_externo, conta_origem_id, revisado, origem_externa)
  VALUES (p_familia, CASE WHEN v_abertura THEN 'abertura' ELSE 'compra_cartao' END::financas.tipo_lancamento,
          CASE WHEN v_abertura THEN p_inicio ELSE v_data END, v_venc1,
          CASE WHEN v_abertura THEN 'Saldo de abertura — ' || v_desc ||
                    CASE WHEN v_n > 1 THEN format(' (parcelas %s–%s/%s)', (SELECT min(numero) FROM _of_parc), (SELECT max(numero) FROM _of_parc), v_n) ELSE '' END
               ELSE v_desc || CASE WHEN v_n > 1 THEN ' (' || v_n || 'x)' ELSE '' END END,
          CASE WHEN v_abertura THEN 'Compra de ' || to_char(v_data, 'DD/MM/YYYY') || ' anterior à data de início' END,
          'g:' || p_grupo, c.conta_id, v_rev, p_fonte)
  RETURNING id INTO v_l;
  INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
  VALUES (v_l, p_familia, v_conta_deb, v_total, 0), (v_l, p_familia, c.conta_id, 0, v_total);

  FOR p IN SELECT * FROM _of_parc ORDER BY numero LOOP
    v_k := v_k + 1;
    INSERT INTO financas.parcelas (familia_id, lancamento_id, cartao_id, numero, total_parcelas, valor, fatura_id)
    VALUES (p_familia, v_l, p_cartao,
            CASE WHEN v_abertura THEN v_k ELSE p.numero END,
            CASE WHEN v_abertura THEN v_qtd ELSE v_n END, p.valor, p.fatura);
  END LOOP;

  UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
   WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = p_grupo AND status IN ('pendente','erro');
  RETURN v_l;
END $$;

-- ---------------------------------------------------------------------------
-- Sincronização de um lote de transações de UMA conta do provedor
--   p_saldo: saldo atual informado pelo provedor (conta: saldo; cartão: limite usado)
--   Retorna resumo com a conciliação (saldo do app × saldo do provedor)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.sincronizar_open_finance(
  p_familia uuid, p_fonte text, p_conta_externa text, p_saldo numeric, p_transacoes jsonb,
  p_saldo_em date DEFAULT financas.hoje())
RETURNS jsonb LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE cfg financas.config_familia; ce financas.contas_externas; v_conta financas.contas; v_cartao financas.cartoes;
        v_ini date; v_recebidas int := 0; v_erros int := 0; v_mov numeric; v_sab numeric; v_l uuid; g record; t record;
        v_cat_conta uuid; v_cat_rev boolean; v_pl uuid; v_eh_pag boolean; v_doc text; v_transf uuid; v_saldo_app numeric; v_par record;
        v_fat uuid; v_ref date; v_desc text;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);
  SELECT * INTO cfg FROM financas.config_familia WHERE familia_id = p_familia;
  IF cfg.data_inicio IS NULL THEN RAISE EXCEPTION 'Defina a data de início com financas.configurar_familia()'; END IF;
  v_ini := cfg.data_inicio;
  SELECT * INTO ce FROM financas.contas_externas
   WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa;
  IF NOT FOUND THEN RAISE EXCEPTION 'Conta externa % não vinculada (financas.vincular_conta_externa)', p_conta_externa; END IF;
  SELECT * INTO v_conta FROM financas.contas WHERE id = ce.conta_id;
  SELECT * INTO v_cartao FROM financas.cartoes WHERE id = ce.cartao_id;
  v_pl := financas.conta_codigo(p_familia, '3.1.1.01');
  PERFORM financas.semear_mapa_categorias(p_familia, p_fonte);

  -- 1) guarda as transações brutas (só PROCESSED; pendentes mudam de id/valor)
  INSERT INTO financas.transacoes_externas (familia_id, fonte, transacao_id, conta_externa_id, data, valor, descricao, grupo, dados)
  SELECT p_familia, p_fonte, e->>'transaction_id', p_conta_externa, (e->>'date')::date,
         CASE WHEN e->>'type' = 'INFLOW' THEN 1 ELSE -1 END * abs((e->>'amount')::numeric),
         coalesce(nullif(trim(e->>'description'), ''), '(sem descrição)'),
         financas.grupo_externo(e, p_conta_externa), e
    FROM jsonb_array_elements(coalesce(p_transacoes, '[]')) e
   WHERE coalesce(e->>'status', 'PROCESSED') = 'PROCESSED' AND (e->>'amount')::numeric <> 0
  ON CONFLICT (familia_id, fonte, transacao_id) DO UPDATE
     SET dados = EXCLUDED.dados, data = EXCLUDED.data, valor = EXCLUDED.valor,
         descricao = EXCLUDED.descricao, grupo = EXCLUDED.grupo
   WHERE financas.transacoes_externas.status IN ('pendente','erro');
  GET DIAGNOSTICS v_recebidas = ROW_COUNT;

  -- 2) saldo de abertura da conta (uma vez): saldo informado − movimentos desde o início
  IF v_cartao.id IS NULL AND NOT ce.abertura_feita AND p_saldo IS NOT NULL THEN
    SELECT coalesce(sum(valor), 0) INTO v_mov FROM financas.transacoes_externas
     WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa
       AND data >= v_ini AND data <= p_saldo_em;
    v_sab := p_saldo - v_mov;
    IF v_sab <> 0 THEN
      INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao, observacao,
                                        conta_origem_id, origem_externa)
      VALUES (p_familia, 'abertura', v_ini, v_ini, 'Saldo de abertura — ' || v_conta.nome,
              format('Saldo informado em %s (R$ %s) menos movimentos desde %s', to_char(p_saldo_em,'DD/MM/YYYY'),
                     p_saldo, to_char(v_ini,'DD/MM/YYYY')), v_conta.id, p_fonte)
      RETURNING id INTO v_l;
      INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
      VALUES (v_l, p_familia, v_conta.id, greatest(v_sab,0), greatest(-v_sab,0)),
             (v_l, p_familia, v_pl, greatest(-v_sab,0), greatest(v_sab,0));
    END IF;
    UPDATE financas.contas_externas SET abertura_feita = true, abertura_lancamento_id = v_l WHERE id = ce.id;
  END IF;

  SET CONSTRAINTS ALL DEFERRED;

  IF v_cartao.id IS NOT NULL THEN
    -- 3a) cartão: compras (agrupando parcelas), depois créditos, depois pagamentos
    FOR g IN SELECT grupo, min(data) AS d FROM financas.transacoes_externas
              WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa
                AND status IN ('pendente','erro') AND valor < 0
              GROUP BY grupo ORDER BY 2, 1 LOOP
      BEGIN
        PERFORM financas._of_compra(p_familia, p_fonte, v_cartao.id, g.grupo, v_ini);
        SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
      EXCEPTION WHEN others THEN
        v_erros := v_erros + 1;
        UPDATE financas.transacoes_externas SET status = 'erro', erro = SQLERRM, processada_em = now()
         WHERE familia_id = p_familia AND fonte = p_fonte AND grupo = g.grupo AND status IN ('pendente','erro');
      END;
    END LOOP;

    FOR t IN SELECT * FROM financas.transacoes_externas
              WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa
                AND status IN ('pendente','erro') AND valor > 0
              ORDER BY (dados->>'operation_type' = 'PAGAMENTO_FATURA'), data, transacao_id LOOP
      BEGIN
        v_eh_pag := t.dados->>'operation_type' = 'PAGAMENTO_FATURA';
        v_ref := coalesce(to_date(t.dados->'credit_card_data'->>'bill_forecast_date', 'YYYY-MM'),
                          date_trunc('month', (t.dados->'credit_card_data'->>'bill_due_date')::date)::date);
        IF t.data < v_ini AND (v_eh_pag OR v_ref IS NULL OR v_ref < date_trunc('month', v_ini)) THEN
          UPDATE financas.transacoes_externas SET status = 'anterior', processada_em = now()
           WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
          CONTINUE;
        END IF;
        IF v_eh_pag THEN
          -- já existe o mesmo pagamento criado a partir da conta? vincula
          SELECT l.id INTO v_l FROM financas.lancamentos l
            JOIN financas.faturas f ON f.id = l.fatura_id
            JOIN financas.partidas pp ON pp.lancamento_id = l.id AND pp.conta_id = v_cartao.conta_id
           WHERE l.familia_id = p_familia AND l.tipo = 'pagamento_fatura' AND f.cartao_id = v_cartao.id
             AND NOT l.estornado AND pp.debito = t.valor AND abs(l.data_competencia - t.data) <= 3
             AND NOT EXISTS (SELECT 1 FROM financas.transacoes_externas x
                              WHERE x.lancamento_id = l.id AND x.conta_externa_id = p_conta_externa)
           LIMIT 1;
          IF v_l IS NULL THEN
            IF v_cartao.conta_pagamento_id IS NULL THEN
              RAISE EXCEPTION 'Cartão % sem conta de pagamento padrão', v_cartao.nome;
            END IF;
            v_l := financas._of_pagamento(v_cartao.id, v_cartao.conta_pagamento_id, t.valor, t.data, p_fonte);
          END IF;
          UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
           WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
          -- o débito correspondente na conta de pagamento vira espelho
          UPDATE financas.transacoes_externas x SET status = 'espelho', lancamento_id = v_l, erro = NULL, processada_em = now()
            FROM financas.contas_externas cx
           WHERE x.familia_id = p_familia AND cx.familia_id = p_familia AND cx.fonte = x.fonte
             AND cx.conta_externa_id = x.conta_externa_id AND cx.conta_id = v_cartao.conta_pagamento_id
             AND x.status IN ('pendente','erro') AND x.valor = -t.valor AND abs(x.data - t.data) <= 3
             AND x.dados->>'operation_type_additional_info' = 'PAGAMENTO_FATURA';
        ELSE
          -- crédito/estorno na fatura
          v_desc := trim(regexp_replace(t.descricao, '\s*\d{1,2}/\d{1,2}\s*$', ''));
          v_fat := financas.fatura_por_referencia(v_cartao.id, coalesce(v_ref, (SELECT referencia FROM financas.faturas
                                                     WHERE id = financas.fatura_da_compra(v_cartao.id, t.data, 0))));
          IF t.data < v_ini THEN
            v_cat_conta := v_pl; v_cat_rev := true;
          ELSE
            SELECT c.conta_id, c.revisado INTO v_cat_conta, v_cat_rev FROM financas._of_categorizar(p_familia, v_desc, t.valor, v_cartao.conta_id,
                                                              t.dados->>'category', t.dados->>'subcategory', true) c;
          END IF;
          INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao, fatura_id,
                                            id_externo, conta_origem_id, revisado, origem_externa)
          VALUES (p_familia, CASE WHEN t.data < v_ini THEN 'abertura' ELSE 'encargo_cartao' END::financas.tipo_lancamento,
                  greatest(t.data, v_ini), (SELECT data_vencimento FROM financas.faturas WHERE id = v_fat),
                  v_desc || ' (crédito na fatura)', v_fat, 'b:' || t.transacao_id, v_cartao.conta_id,
                  v_cat_rev, p_fonte)
          RETURNING id INTO v_l;
          INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
          VALUES (v_l, p_familia, v_cartao.conta_id, t.valor, 0), (v_l, p_familia, v_cat_conta, 0, t.valor);
          UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
           WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
        END IF;
        SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
      EXCEPTION WHEN others THEN
        v_erros := v_erros + 1;
        UPDATE financas.transacoes_externas SET status = 'erro', erro = SQLERRM, processada_em = now()
         WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
      END;
    END LOOP;

  ELSE
    -- 3b) conta (disponível)
    FOR t IN SELECT * FROM financas.transacoes_externas
              WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa
                AND status IN ('pendente','erro')
              ORDER BY data, transacao_id LOOP
      BEGIN
        IF t.data < v_ini THEN
          UPDATE financas.transacoes_externas SET status = 'anterior', processada_em = now()
           WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
          CONTINUE;
        END IF;
        v_l := NULL;
        -- pagamento de fatura: o lado do cartão manda; aqui só espelha (ou cria após 7 dias sem par)
        IF t.dados->>'operation_type_additional_info' = 'PAGAMENTO_FATURA' AND t.valor < 0 THEN
          SELECT x.lancamento_id INTO v_l FROM financas.transacoes_externas x
           WHERE x.familia_id = p_familia AND x.status = 'lancada' AND x.valor = -t.valor
             AND abs(x.data - t.data) <= 3 AND x.dados->>'operation_type' = 'PAGAMENTO_FATURA'
             AND NOT EXISTS (SELECT 1 FROM financas.transacoes_externas y
                              WHERE y.lancamento_id = x.lancamento_id AND y.status = 'espelho')
           LIMIT 1;
          IF v_l IS NOT NULL THEN
            UPDATE financas.transacoes_externas SET status = 'espelho', lancamento_id = v_l, erro = NULL, processada_em = now()
             WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
            CONTINUE;
          END IF;
          IF t.data > p_saldo_em - 7 THEN CONTINUE; END IF;   -- aguarda o lado do cartão
          SELECT * INTO v_cartao FROM financas.cartoes WHERE conta_pagamento_id = v_conta.id AND familia_id = p_familia AND ativo
           ORDER BY created_at LIMIT 1;
          IF v_cartao.id IS NOT NULL THEN
            v_l := financas._of_pagamento(v_cartao.id, v_conta.id, -t.valor, t.data, p_fonte);
            v_cartao := NULL;
            UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
             WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
            SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
            CONTINUE;
          END IF;
        END IF;

        v_doc := regexp_replace(coalesce(t.dados->'counterparty'->>'document_number', ''), '\D', '', 'g');
        IF v_doc <> '' AND v_doc = ANY(cfg.documentos_proprios) THEN
          v_transf := financas.conta_codigo(p_familia, '1.1.3.03');
          IF v_transf IS NULL THEN
            v_transf := financas.criar_conta(p_familia, '1.1.3', 'Transferências entre contas próprias', 'valores_receber');
          END IF;
          v_cat_conta := v_transf; v_cat_rev := true;
        ELSE
          SELECT c.conta_id, c.revisado INTO v_cat_conta, v_cat_rev FROM financas._of_categorizar(p_familia, t.descricao, t.valor, v_conta.id,
                                                            t.dados->>'category', t.dados->>'subcategory', false) c;
        END IF;
        v_l := financas.registrar(jsonb_build_object(
          'familia_id', p_familia, 'data_competencia', t.data, 'descricao', t.descricao,
          'id_externo', 'b:' || t.transacao_id, 'conta_origem_id', v_conta.id,
          'partidas', CASE WHEN t.valor > 0
            THEN jsonb_build_array(jsonb_build_object('conta_id', v_conta.id, 'debito', t.valor),
                                   jsonb_build_object('conta_id', v_cat_conta, 'credito', t.valor))
            ELSE jsonb_build_array(jsonb_build_object('conta_id', v_cat_conta, 'debito', -t.valor),
                                   jsonb_build_object('conta_id', v_conta.id, 'credito', -t.valor)) END));
        UPDATE financas.lancamentos SET revisado = v_cat_rev, origem_externa = p_fonte WHERE id = v_l;
        UPDATE financas.transacoes_externas SET status = 'lancada', lancamento_id = v_l, erro = NULL, processada_em = now()
         WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
        SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
      EXCEPTION WHEN others THEN
        v_erros := v_erros + 1;
        UPDATE financas.transacoes_externas SET status = 'erro', erro = SQLERRM, processada_em = now()
         WHERE familia_id = p_familia AND fonte = p_fonte AND transacao_id = t.transacao_id;
      END;
    END LOOP;
  END IF;

  -- 4) conciliação
  SELECT s.saldo INTO v_saldo_app FROM financas.saldos(p_familia, p_saldo_em) s WHERE s.conta_id = v_conta.id;
  UPDATE financas.contas_externas SET ultimo_saldo = p_saldo, ultima_sync = now() WHERE id = ce.id;

  RETURN jsonb_build_object(
    'conta', v_conta.nome,
    'recebidas', v_recebidas,
    'por_status', (SELECT jsonb_object_agg(status, n) FROM (
                     SELECT status, count(*) n FROM financas.transacoes_externas
                      WHERE familia_id = p_familia AND fonte = p_fonte AND conta_externa_id = p_conta_externa
                      GROUP BY status) z),
    'erros_nesta_execucao', v_erros,
    'saldo_app', coalesce(v_saldo_app, 0),
    'saldo_provedor', p_saldo,
    'diferenca', coalesce(v_saldo_app, 0) - p_saldo);
END $$;

-- ---------------------------------------------------------------------------
-- Revisão
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.marcar_revisado(p_lancamentos uuid[], p_revisado boolean DEFAULT true)
RETURNS int LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_n int;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);
  IF EXISTS (SELECT 1 FROM financas.lancamentos WHERE id = ANY(p_lancamentos) AND NOT financas.pode_editar(familia_id))
     AND current_user IN ('authenticated','anon') THEN
    RAISE EXCEPTION 'Sem permissão' USING ERRCODE = '42501';
  END IF;
  UPDATE financas.lancamentos SET revisado = p_revisado WHERE id = ANY(p_lancamentos) AND revisado <> p_revisado;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END $$;

-- ---------------------------------------------------------------------------
-- reclassificar(): amplia as naturezas permitidas e marca como revisado
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.reclassificar(
  p_partidas uuid[], p_conta_nova uuid, p_motivo text DEFAULT NULL, p_origem text DEFAULT 'manual')
RETURNS int LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_nova financas.contas; v_n int;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);
  SELECT * INTO v_nova FROM financas.contas WHERE id = p_conta_nova;
  IF NOT FOUND OR NOT v_nova.analitica THEN RAISE EXCEPTION 'Conta destino deve ser analítica'; END IF;
  IF v_nova.subtipo IN ('disponivel','cartao') THEN
    RAISE EXCEPTION 'Reclassificação não pode ter disponível/cartão como destino';
  END IF;
  IF EXISTS (SELECT 1 FROM financas.partidas p JOIN financas.contas c ON c.id = p.conta_id
              WHERE p.id = ANY(p_partidas) AND c.subtipo IN ('disponivel','cartao')) THEN
    RAISE EXCEPTION 'Partidas de disponível/cartão não são reclassificáveis (use estorno)';
  END IF;
  -- Nunca para PL/passivo
  IF v_nova.classe IN ('pl','passivo') THEN
    RAISE EXCEPTION 'Destino % (%) não pode ser patrimônio líquido nem passivo', v_nova.codigo, v_nova.classe;
  END IF;
  -- Naturezas permitidas:
  --   • origem "Não classificado" (5.12.1.01) → receita, despesa ou ativo (investimento/valores/bens)
  --   • receita↔receita, despesa↔despesa, despesa↔bens
  --   • ativo↔ativo entre investimentos, valores a receber e bens
  IF EXISTS (SELECT 1 FROM financas.partidas p JOIN financas.contas c ON c.id = p.conta_id
              WHERE p.id = ANY(p_partidas)
                AND NOT (
                  c.codigo = '5.12.1.01'
                  OR (c.classe = v_nova.classe AND c.classe IN ('receita','despesa'))
                  OR (c.classe = 'despesa' AND v_nova.subtipo = 'bens')
                  OR (c.subtipo = 'bens' AND v_nova.classe = 'despesa')
                  OR (c.classe = 'ativo' AND v_nova.classe = 'ativo'
                      AND c.subtipo IN ('investimento_liquidez','investimento_lp','valores_receber','bens')
                      AND v_nova.subtipo IN ('investimento_liquidez','investimento_lp','valores_receber','bens'))
                )) THEN
    RAISE EXCEPTION 'Reclassificação só entre contas de mesma natureza (receita↔receita, despesa↔despesa/bens, investimentos↔investimentos), ou a partir de "Não classificado"';
  END IF;
  IF EXISTS (SELECT 1 FROM financas.partidas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
              WHERE p.id = ANY(p_partidas) AND (l.estornado OR l.tipo = 'estorno')) THEN
    RAISE EXCEPTION 'Lançamento estornado (ou estorno) não é reclassificável';
  END IF;
  IF EXISTS (SELECT 1 FROM financas.partidas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
              WHERE p.id = ANY(p_partidas) AND l.tipo = 'abertura') THEN
    RAISE EXCEPTION 'Saldo de abertura não é reclassificável';
  END IF;

  PERFORM set_config('financas.reclassificando', 'on', true);
  INSERT INTO financas.reclassificacoes (familia_id, partida_id, lancamento_id, conta_anterior, conta_nova, origem, motivo)
  SELECT p.familia_id, p.id, p.lancamento_id, p.conta_id, p_conta_nova, p_origem, p_motivo
    FROM financas.partidas p WHERE p.id = ANY(p_partidas) AND p.conta_id <> p_conta_nova;

  UPDATE financas.partidas SET conta_id = p_conta_nova
   WHERE id = ANY(p_partidas) AND conta_id <> p_conta_nova;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  PERFORM set_config('financas.reclassificando', 'off', true);

  -- quem reclassificou revisou
  UPDATE financas.lancamentos SET revisado = true
   WHERE id IN (SELECT lancamento_id FROM financas.partidas WHERE id = ANY(p_partidas)) AND NOT revisado;
  RETURN v_n;
END $$;

-- ---------------------------------------------------------------------------
-- sugerir_conta(): histórico só de lançamentos revisados, nunca "Não classificado";
-- descrição comparada sem o sufixo de parcelas "(12x)" / "3/12"
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.sugerir_conta(p_familia uuid, p_desc text, p_valor numeric DEFAULT NULL,
                                                  p_conta_fin uuid DEFAULT NULL)
RETURNS TABLE (conta_id uuid, origem text, regra_id uuid, confianca numeric, renomear_para text)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE r financas.regras;
        v_norm text := financas.normalizar(regexp_replace(p_desc, '\s*(\(\d{1,2}x\)|\d{1,2}/\d{1,2})\s*$', ''));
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
     WHERE l.familia_id = p_familia AND NOT l.estornado AND l.revisado
       AND l.tipo IN ('normal','compra_cartao','encargo_cartao')
       AND c.subtipo NOT IN ('disponivel','cartao','valores_receber','contas_pagar','patrimonio')
       AND c.codigo <> '5.12.1.01'
       AND financas.normalizar(regexp_replace(l.descricao, '\s*(\(\d{1,2}x\)|\d{1,2}/\d{1,2})\s*$', '')) = v_norm
       AND v_norm <> ''
  ), agg AS (
    SELECT h.conta_id, sum(h.peso) AS peso, sum(sum(h.peso)) OVER () AS total FROM hist h GROUP BY h.conta_id
  )
  SELECT a.conta_id, 'historico'::text, NULL::uuid, round(a.peso / a.total, 2), NULL::text
    FROM agg a ORDER BY a.peso DESC LIMIT 1;
END $$;

-- ---------------------------------------------------------------------------
-- inicio(): + alerta 'revisar' (lançamentos importados não revisados)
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
    SELECT 'revisar', 'media', format('%s lançamento(s) importado(s) para revisar', count(*))
      FROM financas.lancamentos
     WHERE familia_id = p_familia AND NOT revisado AND NOT estornado HAVING count(*) > 0
    UNION ALL
    SELECT 'importacao', 'media', format('%s transação(ões) importada(s) aguardando revisão', count(*))
      FROM financas.importacao_itens WHERE familia_id = p_familia AND status = 'pendente' HAVING count(*) > 0
    UNION ALL
    SELECT 'sincronizacao', 'alta', format('%s transação(ões) do Open Finance com erro de importação', count(*))
      FROM financas.transacoes_externas WHERE familia_id = p_familia AND status = 'erro' HAVING count(*) > 0
    UNION ALL
    SELECT 'nao_classificado', 'baixa', format('%s lançamento(s) em "Não classificado"', count(DISTINCT p.lancamento_id))
      FROM financas.partidas p JOIN financas.contas c ON c.id = p.conta_id
      JOIN financas.lancamentos l ON l.id = p.lancamento_id
     WHERE p.familia_id = p_familia AND c.codigo = '5.12.1.01' AND NOT l.estornado HAVING count(*) > 0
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
    'alertas', coalesce((SELECT jsonb_agg(to_jsonb(alertas)) FROM alertas), '[]'),
    'para_revisar', (SELECT count(*) FROM financas.lancamentos WHERE familia_id = p_familia AND NOT revisado AND NOT estornado));
$$;

-- ---------------------------------------------------------------------------
-- Permissões: sincronização e funções internas só para service_role/postgres
-- ---------------------------------------------------------------------------
REVOKE EXECUTE ON FUNCTION financas.sincronizar_open_finance(uuid,text,text,numeric,jsonb,date) FROM PUBLIC, authenticated, anon;
REVOKE EXECUTE ON FUNCTION financas._of_compra(uuid,text,uuid,text,date) FROM PUBLIC, authenticated, anon;
REVOKE EXECUTE ON FUNCTION financas._of_pagamento(uuid,uuid,numeric,date,text) FROM PUBLIC, authenticated, anon;
REVOKE EXECUTE ON FUNCTION financas._of_categorizar(uuid,text,numeric,uuid,text,text,boolean) FROM PUBLIC, authenticated, anon;
REVOKE EXECUTE ON FUNCTION financas.vincular_conta_externa(uuid,text,text,uuid,uuid) FROM PUBLIC, authenticated, anon;
REVOKE EXECUTE ON FUNCTION financas.semear_mapa_categorias(uuid,text) FROM PUBLIC, authenticated, anon;
GRANT EXECUTE ON FUNCTION financas.sincronizar_open_finance(uuid,text,text,numeric,jsonb,date),
                          financas.vincular_conta_externa(uuid,text,text,uuid,uuid),
                          financas.semear_mapa_categorias(uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION financas.configurar_familia(uuid,date,text[]), financas.marcar_revisado(uuid[],boolean),
                          financas.fatura_por_referencia(uuid,date), financas.conta_codigo(uuid,text),
                          financas.grupo_externo(jsonb,text) TO authenticated;
