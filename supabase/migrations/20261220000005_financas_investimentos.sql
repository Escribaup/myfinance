-- =============================================================================
-- Finanças Julio — 0005 · Investimentos × CDI
--
-- CDI: série SGS 12 do Banco Central ("Taxa de juros - CDI", % a.d., dias úteis).
--   Fonte: https://api.bcb.gov.br/dados/serie/bcdata.sgs.12/dados?formato=json
--          &dataInicial=dd/MM/aaaa&dataFinal=dd/MM/aaaa
--   Carga: Edge Function `sync-cdi` (service_role) — ver docs/modelo-contabil.md §9.
--
-- Fórmulas (documentadas em docs/modelo-contabil.md §9):
--   CDI acumulado (i, f]  = Π_{d ∈ [i, f)} (1 + taxa_d/100) − 1
--   Retorno (Dietz mod.)  = (V_f − V_i − F) / (V_i + Σ F_k · w_k),  w_k = (f − t_k)/(f − i)
--   % do CDI              = Retorno / CDI acumulado
--   IR regressivo (Lei 11.033/2004, art. 1º): ≤180d 22,5% | 181–360 20% | 361–720 17,5% | >720 15%
--   IOF (Decreto 6.306/2007, Anexo): resgate < 30 dias, % regressivo sobre o rendimento
--   Líquido = Bruto − IOF − IR (IR incide sobre rendimento já líquido de IOF)
-- =============================================================================

CREATE TYPE financas.regime_ir AS ENUM ('regressivo','isento','outro');

-- ---------------------------------------------------------------------------
-- Tabelas de referência (globais, somente leitura para o app)
-- ---------------------------------------------------------------------------
CREATE TABLE financas.cdi_diario (
  data          date PRIMARY KEY,
  taxa          numeric(12,8) NOT NULL CHECK (taxa >= 0),  -- % ao dia (SGS 12)
  fonte         text NOT NULL DEFAULT 'BCB/SGS 12',
  atualizado_em timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE financas.iof_regressivo (
  dias      smallint PRIMARY KEY CHECK (dias BETWEEN 1 AND 29),
  aliquota  numeric(5,2) NOT NULL       -- % sobre o rendimento
);
INSERT INTO financas.iof_regressivo VALUES
 (1,96),(2,93),(3,90),(4,86),(5,83),(6,80),(7,76),(8,73),(9,70),(10,66),
 (11,63),(12,60),(13,56),(14,53),(15,50),(16,46),(17,43),(18,40),(19,36),(20,33),
 (21,30),(22,26),(23,23),(24,20),(25,16),(26,13),(27,10),(28,6),(29,3);

CREATE OR REPLACE FUNCTION financas.aliquota_ir(p_dias int)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN p_dias <= 180 THEN 22.5 WHEN p_dias <= 360 THEN 20
              WHEN p_dias <= 720 THEN 17.5 ELSE 15 END;
$$;
CREATE OR REPLACE FUNCTION financas.aliquota_iof(p_dias int)
RETURNS numeric LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT coalesce((SELECT aliquota FROM financas.iof_regressivo WHERE dias = p_dias), 0);
$$;

-- Fator CDI acumulado: taxas das datas d com p_inicio ≤ d < p_fim
CREATE OR REPLACE FUNCTION financas.cdi_fator(p_inicio date, p_fim date, p_percentual numeric DEFAULT 100)
RETURNS numeric LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT coalesce(exp(sum(ln(1 + (taxa / 100) * p_percentual / 100))), 1)
    FROM financas.cdi_diario WHERE data >= p_inicio AND data < p_fim;
$$;

-- ---------------------------------------------------------------------------
-- Ativos (cada ativo = uma conta analítica de investimento)
-- ---------------------------------------------------------------------------
CREATE TABLE financas.ativos (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id       uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  conta_id         uuid NOT NULL UNIQUE REFERENCES financas.contas(id),
  nome             text NOT NULL,
  tipo             text NOT NULL,      -- cdb | lci | lca | tesouro | fundo | caixinha | poupanca | acao | fii | outro
  emissor          text,
  indexador        text NOT NULL DEFAULT 'cdi' CHECK (indexador IN ('cdi','selic','pre','ipca','outro')),
  taxa_contratada  numeric(10,4),      -- % do CDI (ex. 107.25) ou % a.a.
  regime_ir        financas.regime_ir NOT NULL DEFAULT 'regressivo',
  data_inicio      date NOT NULL,
  vencimento       date,
  ativo            boolean NOT NULL DEFAULT true,
  origem_legado    uuid,               -- ponte: investimentos.carteira.id
  created_at       timestamptz NOT NULL DEFAULT now()
);

-- Marcações a mercado (valor bruto informado pelo extrato/app do banco)
CREATE TABLE financas.posicoes (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id   uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  ativo_id     uuid NOT NULL REFERENCES financas.ativos(id),
  data         date NOT NULL,
  valor_bruto  numeric(14,2) NOT NULL CHECK (valor_bruto >= 0),
  lancamento_id uuid REFERENCES financas.lancamentos(id),
  UNIQUE (ativo_id, data)
);

ALTER TABLE financas.cdi_diario     ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.iof_regressivo ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.ativos         ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.posicoes       ENABLE ROW LEVEL SECURITY;
CREATE POLICY cdi_sel ON financas.cdi_diario     FOR SELECT TO authenticated USING (true);
CREATE POLICY iof_sel ON financas.iof_regressivo FOR SELECT TO authenticated USING (true);
CREATE POLICY ativos_sel ON financas.ativos FOR SELECT TO authenticated USING (financas.eh_membro(familia_id));
CREATE POLICY ativos_ins ON financas.ativos FOR INSERT TO authenticated WITH CHECK (financas.pode_editar(familia_id));
CREATE POLICY ativos_upd ON financas.ativos FOR UPDATE TO authenticated USING (financas.pode_editar(familia_id));
CREATE POLICY posicoes_sel ON financas.posicoes FOR SELECT TO authenticated USING (financas.eh_membro(familia_id));
CREATE POLICY posicoes_ins ON financas.posicoes FOR INSERT TO authenticated WITH CHECK (financas.pode_editar(familia_id));
GRANT SELECT ON financas.cdi_diario, financas.iof_regressivo TO authenticated;
GRANT SELECT, INSERT, UPDATE ON financas.ativos, financas.posicoes TO authenticated;
GRANT ALL ON financas.cdi_diario TO service_role;

-- ---------------------------------------------------------------------------
-- Operações
-- ---------------------------------------------------------------------------
-- Cria ativo + conta (1.1.2 liquidez ou 1.2.1 longo prazo) e registra a aplicação inicial
CREATE OR REPLACE FUNCTION financas.criar_ativo(
  p_familia uuid, p_nome text, p_tipo text, p_liquidez_diaria boolean, p_data date, p_valor numeric,
  p_conta_origem uuid, p_indexador text DEFAULT 'cdi', p_taxa numeric DEFAULT 100,
  p_regime financas.regime_ir DEFAULT 'regressivo', p_vencimento date DEFAULT NULL, p_emissor text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_conta uuid; v_id uuid;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  v_conta := financas.criar_conta(p_familia, CASE WHEN p_liquidez_diaria THEN '1.1.2' ELSE '1.2.1' END, p_nome,
               CASE WHEN p_liquidez_diaria THEN 'investimento_liquidez' ELSE 'investimento_lp' END::financas.subtipo_conta);
  INSERT INTO financas.ativos (familia_id, conta_id, nome, tipo, emissor, indexador, taxa_contratada, regime_ir, data_inicio, vencimento)
  VALUES (p_familia, v_conta, p_nome, p_tipo, p_emissor, p_indexador, p_taxa, p_regime, p_data, p_vencimento)
  RETURNING id INTO v_id;
  IF coalesce(p_valor,0) > 0 THEN
    PERFORM financas.aplicar(v_id, p_data, p_valor, p_conta_origem);
  END IF;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION financas.aplicar(p_ativo uuid, p_data date, p_valor numeric, p_conta_origem uuid)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE a financas.ativos;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT * INTO a FROM financas.ativos WHERE id = p_ativo;
  RETURN financas.registrar(jsonb_build_object('familia_id', a.familia_id, 'data_competencia', p_data,
    'descricao', 'Aplicação ' || a.nome,
    'partidas', jsonb_build_array(jsonb_build_object('conta_id', a.conta_id, 'debito', p_valor),
                                  jsonb_build_object('conta_id', p_conta_origem, 'credito', p_valor))));
END $$;

-- Marcação: grava posição e contabiliza a variação como rendimento (tipo 'investimento')
CREATE OR REPLACE FUNCTION financas.marcar_posicao(p_ativo uuid, p_data date, p_valor_bruto numeric)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE a financas.ativos; v_saldo numeric; v_delta numeric; v_l uuid; v_rend uuid;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT * INTO a FROM financas.ativos WHERE id = p_ativo;
  SELECT saldo INTO v_saldo FROM financas.saldos(a.familia_id, p_data) WHERE conta_id = a.conta_id;
  v_delta := p_valor_bruto - v_saldo;
  v_rend := (SELECT id FROM financas.contas WHERE familia_id = a.familia_id AND codigo = '4.02.1.01');
  IF v_delta <> 0 THEN
    INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao)
    VALUES (a.familia_id, 'investimento', p_data, NULL, 'Rendimento ' || a.nome || ' (marcação)')
    RETURNING id INTO v_l;
    INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito) VALUES
      (v_l, a.familia_id, a.conta_id, greatest(v_delta,0), greatest(-v_delta,0)),
      (v_l, a.familia_id, v_rend,     greatest(-v_delta,0), greatest(v_delta,0));
  END IF;
  INSERT INTO financas.posicoes (familia_id, ativo_id, data, valor_bruto, lancamento_id)
  VALUES (a.familia_id, p_ativo, p_data, p_valor_bruto, v_l)
  ON CONFLICT (ativo_id, data) DO UPDATE SET valor_bruto = EXCLUDED.valor_bruto,
    lancamento_id = coalesce(EXCLUDED.lancamento_id, financas.posicoes.lancamento_id);
  RETURN v_l;
END $$;

-- Resgate: D disponível (líquido) + D IR + D IOF / C ativo (bruto)
CREATE OR REPLACE FUNCTION financas.resgatar(p_ativo uuid, p_data date, p_bruto numeric,
  p_ir numeric, p_iof numeric, p_conta_destino uuid)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE a financas.ativos; v_p jsonb;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  SELECT * INTO a FROM financas.ativos WHERE id = p_ativo;
  v_p := jsonb_build_array(
    jsonb_build_object('conta_id', p_conta_destino, 'debito', p_bruto - coalesce(p_ir,0) - coalesce(p_iof,0)),
    jsonb_build_object('conta_id', a.conta_id, 'credito', p_bruto));
  IF coalesce(p_ir,0) > 0 THEN
    v_p := v_p || jsonb_build_object('conta_id', (SELECT id FROM financas.contas WHERE familia_id = a.familia_id AND codigo = '5.09.1.03'), 'debito', p_ir);
  END IF;
  IF coalesce(p_iof,0) > 0 THEN
    v_p := v_p || jsonb_build_object('conta_id', (SELECT id FROM financas.contas WHERE familia_id = a.familia_id AND codigo = '5.10.1.02'), 'debito', p_iof);
  END IF;
  RETURN financas.registrar(jsonb_build_object('familia_id', a.familia_id, 'data_competencia', p_data,
    'descricao', 'Resgate ' || a.nome, 'partidas', v_p));
END $$;

-- ---------------------------------------------------------------------------
-- Lotes (PEPS) e IR/IOF estimados numa data
-- Lote = aplicação (débito na conta do ativo fora de marcação). Resgates
-- consomem o custo dos lotes mais antigos (PEPS). O rendimento ainda não
-- realizado é rateado entre lotes por custo × dias (aproximação de acúmulo
-- linear); cada lote paga IR pela sua faixa de prazo.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.tributos_estimados(p_ativo uuid, p_data date)
RETURNS TABLE (valor_bruto numeric, custo numeric, rendimento numeric, iof numeric, ir numeric, valor_liquido numeric)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
#variable_conflict use_column
DECLARE a financas.ativos; v_bruto numeric; v_resg numeric; v_rend numeric;
BEGIN
  SELECT * INTO a FROM financas.ativos WHERE id = p_ativo;
  SELECT s.saldo INTO v_bruto FROM financas.saldos(a.familia_id, p_data) s WHERE s.conta_id = a.conta_id;
  SELECT coalesce(sum(p.credito),0) INTO v_resg
    FROM financas.partidas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
   WHERE p.conta_id = a.conta_id AND l.tipo <> 'investimento' AND l.data_competencia <= p_data;

  RETURN QUERY
  WITH lotes AS (
    SELECT l.data_competencia AS dt, p.debito AS custo0,
           sum(p.debito) OVER (ORDER BY l.data_competencia, l.numero) AS acum
      FROM financas.partidas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
     WHERE p.conta_id = a.conta_id AND p.debito > 0 AND l.tipo <> 'investimento' AND l.data_competencia <= p_data
  ), rem AS (   -- custo remanescente após PEPS
    SELECT dt, greatest(0, least(custo0, acum - v_resg)) AS custo, greatest(p_data - dt, 0) AS dias FROM lotes
  ), tot AS (
    SELECT sum(custo) AS custo, sum(custo * greatest(dias,1)) AS peso FROM rem
  ), rat AS (
    SELECT r.*, CASE WHEN t.peso > 0 THEN (v_bruto - t.custo) * r.custo * greatest(r.dias,1) / t.peso ELSE 0 END AS rend
      FROM rem r CROSS JOIN tot t
  ), trib AS (
    SELECT rend,
           CASE WHEN a.regime_ir = 'regressivo' AND rend > 0 THEN rend * financas.aliquota_iof(dias) / 100 ELSE 0 END AS iof,
           dias FROM rat
  )
  SELECT v_bruto, (SELECT custo FROM tot), v_bruto - (SELECT custo FROM tot),
         round(coalesce(sum(t.iof),0), 2),
         round(coalesce(sum(CASE WHEN a.regime_ir = 'regressivo' AND t.rend > 0
                                 THEN (t.rend - t.iof) * financas.aliquota_ir(t.dias) / 100 ELSE 0 END),0), 2),
         v_bruto - round(coalesce(sum(t.iof),0),2)
                 - round(coalesce(sum(CASE WHEN a.regime_ir = 'regressivo' AND t.rend > 0
                                           THEN (t.rend - t.iof) * financas.aliquota_ir(t.dias) / 100 ELSE 0 END),0), 2)
    FROM trib t;
END $$;

-- ---------------------------------------------------------------------------
-- Rentabilidade (Dietz modificado) de um conjunto de contas no período (i, f]
-- Fluxos externos = partidas na conta do ativo cujo lançamento NÃO é marcação.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.rentabilidade(p_familia uuid, p_ativos uuid[], p_inicio date, p_fim date)
RETURNS TABLE (valor_inicial numeric, fluxos numeric, valor_final numeric, ganho numeric,
               retorno_bruto numeric, retorno_liquido numeric, cdi numeric, pct_cdi_bruto numeric, pct_cdi_liquido numeric)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE v0 numeric; v1 numeric; vf numeric; vfw numeric; ir0 numeric; ir1 numeric; v_cdi numeric;
        v_contas uuid[]; v_t numeric := greatest(p_fim - p_inicio, 1);
BEGIN
  SELECT array_agg(conta_id) INTO v_contas FROM financas.ativos WHERE id = ANY(p_ativos) AND familia_id = p_familia;
  SELECT coalesce(sum(saldo),0) INTO v0 FROM financas.saldos(p_familia, p_inicio) WHERE conta_id = ANY(v_contas);
  SELECT coalesce(sum(saldo),0) INTO v1 FROM financas.saldos(p_familia, p_fim)    WHERE conta_id = ANY(v_contas);
  SELECT coalesce(sum(p.debito - p.credito),0),
         coalesce(sum((p.debito - p.credito) * (p_fim - l.data_competencia) / v_t),0)
    INTO vf, vfw
    FROM financas.partidas p JOIN financas.lancamentos l ON l.id = p.lancamento_id
   WHERE p.conta_id = ANY(v_contas) AND l.tipo <> 'investimento'
     AND l.data_competencia > p_inicio AND l.data_competencia <= p_fim;
  SELECT coalesce(sum(t.ir + t.iof),0) INTO ir0 FROM unnest(p_ativos) x(id), financas.tributos_estimados(x.id, p_inicio) t;
  SELECT coalesce(sum(t.ir + t.iof),0) INTO ir1 FROM unnest(p_ativos) x(id), financas.tributos_estimados(x.id, p_fim) t;
  v_cdi := financas.cdi_fator(p_inicio, p_fim) - 1;

  valor_inicial := v0; fluxos := vf; valor_final := v1; ganho := v1 - v0 - vf; cdi := v_cdi;
  retorno_bruto   := CASE WHEN v0 + vfw > 0 THEN (v1 - v0 - vf) / (v0 + vfw) END;
  retorno_liquido := CASE WHEN (v0 - ir0) + vfw > 0 THEN ((v1 - ir1) - (v0 - ir0) - vf) / ((v0 - ir0) + vfw) END;
  pct_cdi_bruto   := CASE WHEN v_cdi > 0 THEN retorno_bruto   / v_cdi * 100 END;
  pct_cdi_liquido := CASE WHEN v_cdi > 0 THEN retorno_liquido / v_cdi * 100 END;
  RETURN NEXT;
END $$;

-- Painel: por ativo e carteira, períodos mês / 12m / desde o início
CREATE OR REPLACE FUNCTION financas.painel_investimentos(p_familia uuid, p_data date)
RETURNS TABLE (ativo_id uuid, nome text, periodo text, valor_final numeric, ganho numeric,
               retorno_bruto numeric, retorno_liquido numeric, cdi numeric, pct_cdi_bruto numeric, pct_cdi_liquido numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH a AS (SELECT id, nome, data_inicio FROM financas.ativos WHERE familia_id = p_familia AND ativo),
  per AS (
    SELECT * FROM (VALUES ('mes'), ('12m'), ('inicio')) v(periodo)
  ), linhas AS (
    SELECT a.id, a.nome, per.periodo, ARRAY[a.id] AS ids,
           CASE per.periodo WHEN 'mes' THEN (date_trunc('month', p_data) - interval '1 day')::date
                            WHEN '12m' THEN (p_data - interval '12 months')::date
                            ELSE a.data_inicio END AS ini
      FROM a CROSS JOIN per
    UNION ALL
    SELECT NULL, 'Carteira', per.periodo, (SELECT array_agg(id) FROM a),
           CASE per.periodo WHEN 'mes' THEN (date_trunc('month', p_data) - interval '1 day')::date
                            WHEN '12m' THEN (p_data - interval '12 months')::date
                            ELSE (SELECT min(data_inicio) FROM a) END
      FROM per WHERE EXISTS (SELECT 1 FROM a)
  )
  SELECT l.id, l.nome, l.periodo, r.valor_final, r.ganho, r.retorno_bruto, r.retorno_liquido, r.cdi,
         r.pct_cdi_bruto, r.pct_cdi_liquido
    FROM linhas l CROSS JOIN LATERAL financas.rentabilidade(p_familia, l.ids, l.ini, p_data) r
   ORDER BY l.id NULLS LAST, l.nome, array_position(ARRAY['mes','12m','inicio'], l.periodo);
$$;

-- Carga do CDI (Edge Function com service_role chama com o JSON do SGS:
-- [{"data":"02/12/2026","valor":"0.055131"}, ...])
CREATE OR REPLACE FUNCTION financas.upsert_cdi(p_serie jsonb)
RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_n int;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);  -- portão: escrita só via RPC (0008)
  -- Autorização por GRANT: só service_role (Edge Function) executa.
  INSERT INTO financas.cdi_diario (data, taxa)
  SELECT to_date(e->>'data', 'DD/MM/YYYY'), replace(e->>'valor', ',', '.')::numeric
    FROM jsonb_array_elements(p_serie) e
  ON CONFLICT (data) DO UPDATE SET taxa = EXCLUDED.taxa, atualizado_em = now();
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END $$;
REVOKE EXECUTE ON FUNCTION financas.upsert_cdi(jsonb) FROM public, authenticated, anon;
GRANT EXECUTE ON FUNCTION financas.upsert_cdi(jsonb) TO service_role;

GRANT EXECUTE ON FUNCTION financas.aliquota_ir(int), financas.aliquota_iof(int), financas.cdi_fator(date,date,numeric),
  financas.criar_ativo(uuid,text,text,boolean,date,numeric,uuid,text,numeric,financas.regime_ir,date,text),
  financas.aplicar(uuid,date,numeric,uuid), financas.marcar_posicao(uuid,date,numeric),
  financas.resgatar(uuid,date,numeric,numeric,numeric,uuid), financas.tributos_estimados(uuid,date),
  financas.rentabilidade(uuid,uuid[],date,date), financas.painel_investimentos(uuid,date) TO authenticated;
