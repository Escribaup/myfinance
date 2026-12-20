-- =============================================================================
-- Finanças Julio — 0002 · Operações (RPCs transacionais)
-- Toda escrita do app passa por estas funções: cada chamada PostgREST é UMA
-- transação, então cabeçalho + partidas + parcelas são validados juntos no COMMIT.
-- Funções SECURITY INVOKER: RLS continua valendo.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.conta_por_subtipo(p_familia uuid, p_subtipo financas.subtipo_conta)
RETURNS uuid LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT id FROM financas.contas
   WHERE familia_id = p_familia AND subtipo = p_subtipo AND analitica AND ativo
   ORDER BY codigo LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION financas.categoria_por_papel(p_familia uuid, p_papel text)
RETURNS uuid LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT id FROM financas.categorias WHERE familia_id = p_familia AND papel = p_papel;
$$;

-- Data de fechamento/vencimento de um mês, respeitando meses curtos
CREATE OR REPLACE FUNCTION financas.dia_no_mes(p_mes date, p_dia int)
RETURNS date LANGUAGE sql IMMUTABLE AS $$
  SELECT make_date(extract(year FROM p_mes)::int, extract(month FROM p_mes)::int,
                   least(p_dia, extract(day FROM (date_trunc('month', p_mes) + interval '1 month - 1 day'))::int));
$$;

-- Fatura (criada sob demanda) de uma compra na data p_data, deslocada p_offset meses.
-- Regra: compra ANTES do dia de fechamento entra na fatura que fecha naquele mês;
-- compra NO dia do fechamento ou depois vai para a fatura seguinte ("melhor dia de compra").
CREATE OR REPLACE FUNCTION financas.fatura_da_compra(p_cartao uuid, p_data date, p_offset int DEFAULT 0)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE c financas.cartoes; v_mes_fech date; v_fech date; v_venc date; v_id uuid;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT * INTO c FROM financas.cartoes WHERE id = p_cartao;
  IF NOT FOUND THEN RAISE EXCEPTION 'Cartão não encontrado'; END IF;
  v_mes_fech := date_trunc('month', p_data)::date;
  IF p_data >= financas.dia_no_mes(v_mes_fech, c.dia_fechamento) THEN
    v_mes_fech := (v_mes_fech + interval '1 month')::date;
  END IF;
  v_mes_fech := (v_mes_fech + make_interval(months => p_offset))::date;
  v_fech := financas.dia_no_mes(v_mes_fech, c.dia_fechamento);
  v_venc := financas.dia_no_mes(v_mes_fech, c.dia_vencimento);
  IF v_venc <= v_fech THEN
    v_venc := financas.dia_no_mes((v_mes_fech + interval '1 month')::date, c.dia_vencimento);
  END IF;
  SELECT id INTO v_id FROM financas.faturas
   WHERE cartao_id = p_cartao AND referencia = date_trunc('month', v_venc)::date;
  IF v_id IS NULL THEN
    INSERT INTO financas.faturas (familia_id, cartao_id, referencia, data_fechamento, data_vencimento)
    VALUES (c.familia_id, p_cartao, date_trunc('month', v_venc)::date, v_fech, v_venc)
    RETURNING id INTO v_id;
  END IF;
  RETURN v_id;
END $$;

-- ---------------------------------------------------------------------------
-- registrar(): lançamento genérico de N partidas.
-- p jsonb = { familia_id, data_competencia, data_pagamento?, descricao, tipo?,
--             observacao?, fatura_id?, id_externo?, conta_origem_id?,
--             partidas: [{conta_id, debito?, credito?, historico?}] }
-- Se movimenta disponível e data_pagamento ≠ data_competencia, DESDOBRA em dois
-- lançamentos via Valores a receber (entrada) / Contas a pagar (saída):
--   L1 (competência): resultado × conta transitória
--   L2 (pagamento)  : conta transitória × disponível
-- Retorna o id do lançamento de competência.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.registrar(p jsonb)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
  v_fam uuid := (p->>'familia_id')::uuid;
  v_comp date := (p->>'data_competencia')::date;
  v_pag date := nullif(p->>'data_pagamento','')::date;
  v_tipo financas.tipo_lancamento := coalesce(p->>'tipo','normal')::financas.tipo_lancamento;
  v_l1 uuid; v_l2 uuid; v_item jsonb; v_conta financas.contas;
  v_desdobra boolean := false; v_trans_rec uuid; v_trans_pag uuid;
  v_d numeric; v_c numeric;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  IF v_comp IS NULL THEN RAISE EXCEPTION 'data_competencia é obrigatória'; END IF;
  IF jsonb_typeof(p->'partidas') <> 'array' OR jsonb_array_length(p->'partidas') < 2 THEN
    RAISE EXCEPTION 'Informe ao menos 2 partidas';
  END IF;

  -- Há disponível?
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p->'partidas') e
               JOIN financas.contas c ON c.id = (e->>'conta_id')::uuid
              WHERE c.subtipo = 'disponivel') THEN
    v_pag := coalesce(v_pag, v_comp);
    v_desdobra := v_pag <> v_comp;
  END IF;

  INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao,
                                    observacao, fatura_id, id_externo, conta_origem_id)
  VALUES (v_fam, v_tipo, v_comp, CASE WHEN v_desdobra THEN NULL ELSE v_pag END, p->>'descricao',
          p->>'observacao', nullif(p->>'fatura_id','')::uuid, p->>'id_externo',
          nullif(p->>'conta_origem_id','')::uuid)
  RETURNING id INTO v_l1;

  IF v_desdobra THEN
    v_trans_rec := financas.conta_por_subtipo(v_fam, 'valores_receber');
    v_trans_pag := financas.conta_por_subtipo(v_fam, 'contas_pagar');
    IF v_trans_rec IS NULL OR v_trans_pag IS NULL THEN
      RAISE EXCEPTION 'Plano sem contas de Valores a receber / Contas a pagar para desdobrar competência × caixa';
    END IF;
    INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao, liquidacao_de, observacao)
    VALUES (v_fam, 'normal', v_pag, v_pag, p->>'descricao' || ' (liquidação)', v_l1,
            'Liquidação financeira do lançamento de competência ' || v_comp::text)
    RETURNING id INTO v_l2;
  END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p->'partidas') LOOP
    SELECT * INTO v_conta FROM financas.contas WHERE id = (v_item->>'conta_id')::uuid;
    v_d := coalesce((v_item->>'debito')::numeric, 0);
    v_c := coalesce((v_item->>'credito')::numeric, 0);
    IF v_desdobra AND v_conta.subtipo = 'disponivel' THEN
      -- L1: transitória no lugar do disponível
      INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito, historico)
      VALUES (v_l1, v_fam, CASE WHEN v_d > 0 THEN v_trans_rec ELSE v_trans_pag END, v_d, v_c, v_item->>'historico');
      -- L2: disponível × transitória
      INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
      VALUES (v_l2, v_fam, v_conta.id, v_d, v_c),
             (v_l2, v_fam, CASE WHEN v_d > 0 THEN v_trans_rec ELSE v_trans_pag END, v_c, v_d);
    ELSE
      INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito, historico)
      VALUES (v_l1, v_fam, v_conta.id, v_d, v_c, v_item->>'historico');
    END IF;
  END LOOP;
  RETURN v_l1;
END $$;

-- ---------------------------------------------------------------------------
-- compra_cartao(): compra à vista ou parcelada.
-- Contabiliza o passivo INTEIRO na data da compra (D categoria/bem, C cartão) e
-- gera N parcelas vinculadas às faturas futuras. Resto de centavos na 1ª parcela.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.compra_cartao(
  p_cartao uuid, p_data date, p_descricao text, p_valor numeric, p_conta_debito uuid,
  p_parcelas int DEFAULT 1, p_id_externo text DEFAULT NULL, p_observacao text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE c financas.cartoes; v_l uuid; v_base numeric; v_resto numeric; i int; v_f1 uuid; v_venc1 date;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  IF p_valor <= 0 THEN RAISE EXCEPTION 'Valor deve ser positivo'; END IF;
  IF p_parcelas < 1 OR p_parcelas > 99 THEN RAISE EXCEPTION 'Parcelas entre 1 e 99'; END IF;
  SELECT * INTO c FROM financas.cartoes WHERE id = p_cartao;
  IF NOT FOUND THEN RAISE EXCEPTION 'Cartão não encontrado'; END IF;

  v_f1 := financas.fatura_da_compra(p_cartao, p_data, 0);
  SELECT data_vencimento INTO v_venc1 FROM financas.faturas WHERE id = v_f1;

  INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao,
                                    observacao, id_externo, conta_origem_id)
  VALUES (c.familia_id, 'compra_cartao', p_data, v_venc1,
          p_descricao || CASE WHEN p_parcelas > 1 THEN ' (' || p_parcelas || 'x)' ELSE '' END,
          p_observacao, p_id_externo, c.conta_id)
  RETURNING id INTO v_l;

  INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
  VALUES (v_l, c.familia_id, p_conta_debito, p_valor, 0),
         (v_l, c.familia_id, c.conta_id, 0, p_valor);

  v_base  := trunc(p_valor / p_parcelas, 2);
  v_resto := p_valor - v_base * p_parcelas;
  FOR i IN 1..p_parcelas LOOP
    INSERT INTO financas.parcelas (familia_id, lancamento_id, cartao_id, numero, total_parcelas, valor, fatura_id)
    VALUES (c.familia_id, v_l, p_cartao, i, p_parcelas,
            v_base + CASE WHEN i = 1 THEN v_resto ELSE 0 END,
            financas.fatura_da_compra(p_cartao, p_data, i - 1));
  END LOOP;
  RETURN v_l;
END $$;

-- ---------------------------------------------------------------------------
-- pagar_fatura(): total ou parcial. Parcial ⇒ saldo vai ao rotativo
-- (aparece como saldo_anterior da próxima fatura). Encargos: lancar_encargo().
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.pagar_fatura(
  p_fatura uuid, p_valor numeric, p_data date, p_conta_pagamento uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE f financas.faturas; c financas.cartoes; v_l uuid; v_conta uuid;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  IF p_valor <= 0 THEN RAISE EXCEPTION 'Valor do pagamento deve ser positivo'; END IF;
  SELECT * INTO f FROM financas.faturas WHERE id = p_fatura;
  IF NOT FOUND THEN RAISE EXCEPTION 'Fatura não encontrada'; END IF;
  SELECT * INTO c FROM financas.cartoes WHERE id = f.cartao_id;
  v_conta := coalesce(p_conta_pagamento, c.conta_pagamento_id);
  IF v_conta IS NULL THEN RAISE EXCEPTION 'Informe a conta de pagamento'; END IF;

  INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao, fatura_id)
  VALUES (f.familia_id, 'pagamento_fatura', p_data, p_data,
          'Pagamento fatura ' || c.nome || ' ' || to_char(f.referencia, 'MM/YYYY'), p_fatura)
  RETURNING id INTO v_l;
  INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
  VALUES (v_l, f.familia_id, c.conta_id, p_valor, 0),
         (v_l, f.familia_id, v_conta, 0, p_valor);
  RETURN v_l;
END $$;

-- Juros do rotativo, IOF, multa, anuidade: D despesa / C cartão, na fatura indicada
CREATE OR REPLACE FUNCTION financas.lancar_encargo(
  p_fatura uuid, p_conta_despesa uuid, p_valor numeric, p_data date, p_descricao text)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE f financas.faturas; c financas.cartoes; v_l uuid;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT * INTO f FROM financas.faturas WHERE id = p_fatura;
  SELECT * INTO c FROM financas.cartoes WHERE id = f.cartao_id;
  INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao, fatura_id)
  VALUES (f.familia_id, 'encargo_cartao', p_data, f.data_vencimento, p_descricao, p_fatura)
  RETURNING id INTO v_l;
  INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
  VALUES (v_l, f.familia_id, p_conta_despesa, p_valor, 0),
         (v_l, f.familia_id, c.conta_id, 0, p_valor);
  RETURN v_l;
END $$;

-- ---------------------------------------------------------------------------
-- Parcelas: mover, ajustar valores, antecipar
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.mover_parcela(p_parcela uuid, p_fatura_destino uuid)
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE pa financas.parcelas; fd financas.faturas; v_compra date;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);
  SELECT * INTO pa FROM financas.parcelas WHERE id = p_parcela;
  IF NOT FOUND THEN RAISE EXCEPTION 'Parcela não encontrada'; END IF;
  SELECT * INTO fd FROM financas.faturas WHERE id = p_fatura_destino;
  IF NOT FOUND OR fd.cartao_id <> pa.cartao_id THEN
    RAISE EXCEPTION 'A fatura destino precisa ser do mesmo cartão da parcela';
  END IF;
  SELECT data_competencia INTO v_compra FROM financas.lancamentos WHERE id = pa.lancamento_id;
  IF fd.data_fechamento <= v_compra THEN
    RAISE EXCEPTION 'A fatura destino fecha em % (antes da compra, em %)',
      to_char(fd.data_fechamento,'DD/MM/YYYY'), to_char(v_compra,'DD/MM/YYYY');
  END IF;
  UPDATE financas.parcelas SET fatura_id = p_fatura_destino WHERE id = p_parcela;
END $$;

-- Redefine os valores das parcelas (array na ordem 1..N). A soma deve continuar
-- igual ao valor da compra (verificado no COMMIT).
CREATE OR REPLACE FUNCTION financas.ajustar_parcelas(p_lancamento uuid, p_valores numeric[])
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE i int;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  IF array_length(p_valores,1) <> (SELECT count(*) FROM financas.parcelas WHERE lancamento_id = p_lancamento) THEN
    RAISE EXCEPTION 'Quantidade de valores difere da quantidade de parcelas';
  END IF;
  FOR i IN 1..array_length(p_valores,1) LOOP
    UPDATE financas.parcelas SET valor = p_valores[i] WHERE lancamento_id = p_lancamento AND numero = i;
  END LOOP;
END $$;

-- Antecipa as p_qtd ÚLTIMAS parcelas em aberto para a fatura destino (padrão de
-- mercado: da última para a primeira). Desconto opcional ⇒ D cartão / C receita
-- de descontos obtidos, vinculado à fatura destino.
CREATE OR REPLACE FUNCTION financas.antecipar_parcelas(
  p_lancamento uuid, p_qtd int, p_fatura_destino uuid,
  p_desconto numeric DEFAULT 0, p_conta_desconto uuid DEFAULT NULL, p_data date DEFAULT financas.hoje())
RETURNS int LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_n int; f financas.faturas; c financas.cartoes; v_l uuid;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT * INTO f FROM financas.faturas WHERE id = p_fatura_destino;
  WITH alvo AS (
    SELECT p.id FROM financas.parcelas p
      JOIN financas.v_faturas_base vf ON vf.id = p.fatura_id
     WHERE p.lancamento_id = p_lancamento AND vf.total_pago = 0 AND p.fatura_id <> p_fatura_destino
     ORDER BY p.numero DESC LIMIT p_qtd
  )
  UPDATE financas.parcelas p SET fatura_id = p_fatura_destino, antecipada = true
    FROM alvo WHERE p.id = alvo.id;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 0 THEN RAISE EXCEPTION 'Nenhuma parcela em aberto para antecipar'; END IF;

  IF coalesce(p_desconto,0) > 0 THEN
    SELECT * INTO c FROM financas.cartoes WHERE id = f.cartao_id;
    INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao, fatura_id)
    VALUES (f.familia_id, 'antecipacao', p_data, f.data_vencimento, 'Desconto por antecipação de parcelas', p_fatura_destino)
    RETURNING id INTO v_l;
    INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito)
    VALUES (v_l, f.familia_id, c.conta_id, p_desconto, 0),
           (v_l, f.familia_id, coalesce(p_conta_desconto,
              (SELECT id FROM financas.contas WHERE familia_id = f.familia_id AND codigo = '4.02.1.03')), 0, p_desconto);
  END IF;
  RETURN v_n;
END $$;

-- ---------------------------------------------------------------------------
-- estornar(): lançamento espelho (D↔C). Nunca apaga.
-- Estorno de compra no cartão: crédito na próxima fatura sem pagamento.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.estornar(p_lancamento uuid, p_motivo text DEFAULT NULL, p_data date DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE o financas.lancamentos; v_e uuid; v_fat uuid; v_cartao uuid;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT * INTO o FROM financas.lancamentos WHERE id = p_lancamento FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Lançamento não encontrado'; END IF;
  IF o.estornado THEN RAISE EXCEPTION 'Lançamento já estornado'; END IF;
  IF o.tipo = 'estorno' THEN RAISE EXCEPTION 'Não se estorna um estorno; faça novo lançamento'; END IF;

  v_fat := o.fatura_id;
  IF o.tipo = 'compra_cartao' THEN
    SELECT cartao_id INTO v_cartao FROM financas.parcelas WHERE lancamento_id = o.id LIMIT 1;
    SELECT vf.id INTO v_fat FROM financas.v_faturas_base vf
     WHERE vf.cartao_id = v_cartao AND vf.total_pago = 0
       AND vf.data_fechamento > coalesce(p_data, financas.hoje())
     ORDER BY vf.referencia LIMIT 1;
    IF v_fat IS NULL THEN
      SELECT cartao_id INTO v_cartao FROM financas.parcelas WHERE lancamento_id = o.id LIMIT 1;
      v_fat := financas.fatura_da_compra(v_cartao, coalesce(p_data, financas.hoje()), 0);
    END IF;
  END IF;

  INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao,
                                    observacao, estorno_de, fatura_id)
  VALUES (o.familia_id, 'estorno', coalesce(p_data, o.data_competencia),
          CASE WHEN p_data IS NULL THEN o.data_pagamento
               WHEN o.data_pagamento IS NULL THEN NULL ELSE p_data END,
          'Estorno: ' || o.descricao, p_motivo, o.id, v_fat)
  RETURNING id INTO v_e;

  INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito, historico)
  SELECT v_e, familia_id, conta_id, credito, debito, 'Estorno'
    FROM financas.partidas WHERE lancamento_id = o.id;

  -- Parcelas ainda não cobradas (faturas posteriores à do estorno, sem pagamento) vêm para a
  -- fatura do estorno: ali parcelas + estorno se anulam, e o previsto das faturas futuras zera.
  IF o.tipo = 'compra_cartao' THEN
    UPDATE financas.parcelas pa SET fatura_id = v_fat
      FROM financas.faturas f
     WHERE pa.lancamento_id = o.id AND f.id = pa.fatura_id
       AND f.data_fechamento > (SELECT data_fechamento FROM financas.faturas WHERE id = v_fat)
       AND NOT EXISTS (SELECT 1 FROM financas.lancamentos lp
                        WHERE lp.fatura_id = f.id AND lp.tipo = 'pagamento_fatura');
  END IF;

  UPDATE financas.lancamentos SET estornado = true WHERE id = o.id;
  RETURN v_e;
END $$;

-- ---------------------------------------------------------------------------
-- reclassificar(): troca a conta de partidas (categoria) com trilha.
-- Proibido tocar disponível/cartão (mudaria caixa ou fatura).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.reclassificar(
  p_partidas uuid[], p_conta_nova uuid, p_motivo text DEFAULT NULL, p_origem text DEFAULT 'manual')
RETURNS int LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_nova financas.contas; v_n int;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT * INTO v_nova FROM financas.contas WHERE id = p_conta_nova;
  IF NOT FOUND OR NOT v_nova.analitica THEN RAISE EXCEPTION 'Conta destino deve ser analítica'; END IF;
  IF v_nova.subtipo IN ('disponivel','cartao') THEN
    RAISE EXCEPTION 'Reclassificação não pode ter disponível/cartão como destino';
  END IF;
  IF EXISTS (SELECT 1 FROM financas.partidas p JOIN financas.contas c ON c.id = p.conta_id
              WHERE p.id = ANY(p_partidas) AND c.subtipo IN ('disponivel','cartao')) THEN
    RAISE EXCEPTION 'Partidas de disponível/cartão não são reclassificáveis (use estorno)';
  END IF;
  -- Só reclassifica entre contas de mesma natureza: receita↔receita, despesa↔despesa,
  -- e despesa↔bens (ex.: notebook lançado como despesa vira imobilizado). Nunca PL/passivo.
  IF v_nova.classe IN ('pl','passivo') OR (v_nova.classe = 'ativo' AND v_nova.subtipo <> 'bens') THEN
    RAISE EXCEPTION 'Destino % (%) não é categoria de resultado nem bem', v_nova.codigo, v_nova.classe;
  END IF;
  IF EXISTS (SELECT 1 FROM financas.partidas p JOIN financas.contas c ON c.id = p.conta_id
              WHERE p.id = ANY(p_partidas)
                AND NOT (c.classe = v_nova.classe
                         OR (c.classe = 'despesa' AND v_nova.subtipo = 'bens')
                         OR (c.subtipo = 'bens' AND v_nova.classe = 'despesa'))) THEN
    RAISE EXCEPTION 'Reclassificação só entre contas de mesma natureza (receita↔receita, despesa↔despesa/bens)';
  END IF;
  IF EXISTS (SELECT 1 FROM financas.partidas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
              WHERE p.id = ANY(p_partidas) AND (l.estornado OR l.tipo = 'estorno')) THEN
    RAISE EXCEPTION 'Lançamento estornado (ou estorno) não é reclassificável';
  END IF;

  PERFORM set_config('financas.reclassificando', 'on', true);
  INSERT INTO financas.reclassificacoes (familia_id, partida_id, lancamento_id, conta_anterior, conta_nova, origem, motivo)
  SELECT p.familia_id, p.id, p.lancamento_id, p.conta_id, p_conta_nova, p_origem, p_motivo
    FROM financas.partidas p WHERE p.id = ANY(p_partidas) AND p.conta_id <> p_conta_nova;

  UPDATE financas.partidas SET conta_id = p_conta_nova
   WHERE id = ANY(p_partidas) AND conta_id <> p_conta_nova;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  PERFORM set_config('financas.reclassificando', 'off', true);
  RETURN v_n;
END $$;

-- ---------------------------------------------------------------------------
-- lancar_rapido(): o "3 toques" do mobile (valor → categoria → conta/cartão).
-- Se a conta financeira é cartão ⇒ compra_cartao; receita ⇒ entrada; senão saída.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.lancar_rapido(
  p_familia uuid, p_valor numeric, p_conta_categoria uuid, p_conta_financeira uuid,
  p_descricao text DEFAULT NULL, p_data date DEFAULT financas.hoje(),
  p_parcelas int DEFAULT 1, p_data_pagamento date DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_cat financas.contas; v_fin financas.contas; v_cartao uuid; v_desc text;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT * INTO v_cat FROM financas.contas WHERE id = p_conta_categoria AND familia_id = p_familia;
  SELECT * INTO v_fin FROM financas.contas WHERE id = p_conta_financeira AND familia_id = p_familia;
  IF v_cat.id IS NULL OR v_fin.id IS NULL THEN RAISE EXCEPTION 'Conta inválida'; END IF;
  v_desc := coalesce(nullif(trim(p_descricao),''), v_cat.nome);

  IF v_fin.subtipo = 'cartao' THEN
    SELECT id INTO v_cartao FROM financas.cartoes WHERE conta_id = v_fin.id;
    RETURN financas.compra_cartao(v_cartao, p_data, v_desc, p_valor, v_cat.id, p_parcelas);
  END IF;

  RETURN financas.registrar(jsonb_build_object(
    'familia_id', p_familia, 'data_competencia', p_data,
    'data_pagamento', coalesce(p_data_pagamento, p_data), 'descricao', v_desc,
    'partidas', CASE WHEN v_cat.natureza = 'C'
      THEN jsonb_build_array(jsonb_build_object('conta_id', v_fin.id, 'debito', p_valor),
                             jsonb_build_object('conta_id', v_cat.id, 'credito', p_valor))
      ELSE jsonb_build_array(jsonb_build_object('conta_id', v_cat.id, 'debito', p_valor),
                             jsonb_build_object('conta_id', v_fin.id, 'credito', p_valor)) END));
END $$;

GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA financas TO authenticated;
