-- =============================================================================
-- Finanças Julio — 0024 · Tela Investimentos × CDI (ISSUE-05)
--
-- * A posição diária vem do banco (bruto e líquido) e NÃO gera lançamento.
--   O rendimento é lançado uma vez por mês, por investimento.
-- * Rendimento é reconhecido pela contrapartida em 4.02.1.x, e não pelo tipo do
--   lançamento: os rendimentos antigos têm tipo 'normal' e pareciam aplicações.
-- * % do CDI = ganho / ganho que as MESMAS entradas e saídas teriam a 100% do CDI.
-- * Só acrescenta objetos: as funções da 0005 continuam como estão.
--
-- DOWN (perde vínculos, valores líquidos e parâmetros; lançamentos e posições ficam):
--   DROP FUNCTION financas.investimentos_serie(uuid, date, date);
--   DROP FUNCTION financas.investimentos_tela(uuid, date);
--   DROP FUNCTION financas.lancar_rendimentos(uuid, date, boolean, uuid);
--   DROP FUNCTION financas.registrar_posicoes(uuid, text, date, jsonb);
--   DROP FUNCTION financas._desempenho_ativo(uuid, date, date);
--   DROP FUNCTION financas._valor_ativo(uuid, date);
--   DROP FUNCTION financas._movimentos_ativo(uuid);
--   DROP TABLE financas.ativos_externos;
--   ALTER TABLE financas.posicoes DROP COLUMN valor_liquido, DROP COLUMN fonte;
--   ALTER TABLE financas.ativos DROP COLUMN acompanha_cdi, DROP COLUMN comparar_desde, DROP COLUMN grupo_externo;
-- =============================================================================

ALTER TABLE financas.ativos
  ADD COLUMN acompanha_cdi  boolean NOT NULL DEFAULT true,  -- false: só valor, sem comparação (ex.: cripto)
  ADD COLUMN comparar_desde date,                           -- data-base da comparação (nulo = data_inicio)
  ADD COLUMN grupo_externo  text;                           -- 'fonte:produto' cujos papéis novos entram sozinhos neste ativo
CREATE UNIQUE INDEX ativos_grupo_externo ON financas.ativos (familia_id, grupo_externo) WHERE grupo_externo IS NOT NULL;

ALTER TABLE financas.posicoes
  ADD COLUMN valor_liquido numeric(14,2) CHECK (valor_liquido >= 0),
  ADD COLUMN fonte text NOT NULL DEFAULT 'extrato';

-- Papéis vistos no Open Finance. Vários papéis podem formar um ativo (Cofrinhos).
-- ativo_id nulo = papel com saldo ainda sem cadastro (a tela avisa).
CREATE TABLE financas.ativos_externos (
  familia_id   uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  fonte        text NOT NULL,
  id_externo   text NOT NULL,
  ativo_id     uuid REFERENCES financas.ativos(id),
  nome         text,
  ultimo_bruto numeric(14,2) NOT NULL DEFAULT 0,
  ultima_data  date,
  PRIMARY KEY (familia_id, fonte, id_externo)
);
CREATE INDEX ativos_externos_ativo ON financas.ativos_externos (ativo_id);
ALTER TABLE financas.ativos_externos ENABLE ROW LEVEL SECURITY;
CREATE POLICY ativos_externos_sel ON financas.ativos_externos FOR SELECT TO authenticated
  USING (familia_id = ANY (ARRAY(SELECT financas._minhas_familias())));
GRANT SELECT ON financas.ativos_externos TO authenticated;
GRANT SELECT, INSERT, UPDATE ON financas.ativos_externos, financas.ativos, financas.posicoes TO service_role;

-- Movimentos do ativo por dia: aplicações (+) e resgates (−) separados dos rendimentos
CREATE FUNCTION financas._movimentos_ativo(p_ativo uuid)
RETURNS TABLE (data date, fluxo numeric, rendimento numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH m AS (
    SELECT l.data_competencia AS d, p.debito - p.credito AS v,
           EXISTS (SELECT 1 FROM financas.partidas q JOIN financas.contas c ON c.id = q.conta_id
                    WHERE q.lancamento_id = l.id AND c.codigo LIKE '4.02.1.%') AS rend
      FROM financas.ativos a
      JOIN financas.partidas p ON p.conta_id = a.conta_id
      JOIN financas.lancamentos l ON l.id = p.lancamento_id
     WHERE a.id = p_ativo
  )
  SELECT d, coalesce(sum(v) FILTER (WHERE NOT rend), 0), coalesce(sum(v) FILTER (WHERE rend), 0) FROM m GROUP BY d;
$$;

-- Valor bruto: última posição do banco + movimentos depois dela; sem posição, saldo contábil
CREATE FUNCTION financas._valor_ativo(p_ativo uuid, p_data date)
RETURNS numeric LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH pos AS (SELECT data, valor_bruto FROM financas.posicoes
                WHERE ativo_id = p_ativo AND data <= p_data ORDER BY data DESC LIMIT 1)
  SELECT coalesce((SELECT valor_bruto FROM pos), 0)
       + coalesce((SELECT sum(m.fluxo + CASE WHEN EXISTS (SELECT 1 FROM pos) THEN 0 ELSE m.rendimento END)
                     FROM financas._movimentos_ativo(p_ativo) m
                    WHERE m.data <= p_data AND m.data > coalesce((SELECT data FROM pos), '-infinity'::date)), 0);
$$;

-- Desempenho entre p_inicio e a última data com valor conhecido (posição ou rendimento lançado) até p_fim
CREATE FUNCTION financas._desempenho_ativo(p_ativo uuid, p_inicio date, p_fim date)
RETURNS TABLE (inicio date, fim date, ganho numeric, ganho_cdi numeric, capital_dias numeric)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE v0 numeric; v1 numeric; vf numeric; vc numeric; vd numeric; v_cdi_ate date;
BEGIN
  SELECT greatest(p_inicio, coalesce(a.comparar_desde, a.data_inicio)) INTO inicio
    FROM financas.ativos a WHERE a.id = p_ativo AND a.acompanha_cdi;
  SELECT max(x.data) INTO fim FROM financas.posicoes x WHERE x.ativo_id = p_ativo AND x.data <= p_fim;
  IF fim IS NULL THEN
    SELECT max(m.data) INTO fim FROM financas._movimentos_ativo(p_ativo) m WHERE m.rendimento <> 0 AND m.data <= p_fim;
  END IF;
  IF inicio IS NULL OR fim IS NULL OR fim <= inicio THEN RETURN; END IF;

  v0 := financas._valor_ativo(p_ativo, inicio);
  v1 := financas._valor_ativo(p_ativo, fim);
  SELECT coalesce(sum(m.fluxo), 0), coalesce(sum(m.fluxo * (financas.cdi_fator(m.data, fim) - 1)), 0),
         coalesce(sum(m.fluxo * (fim - m.data)), 0)
    INTO vf, vc, vd
    FROM financas._movimentos_ativo(p_ativo) m WHERE m.data > inicio AND m.data <= fim AND m.fluxo <> 0;
  ganho := v1 - v0 - vf;
  capital_dias := v0 * (fim - inicio) + vd;
  -- Série do CDI atrasada mais de 5 dias: não compara (evita % inflado)
  SELECT max(c.data) INTO v_cdi_ate FROM financas.cdi_diario c;
  IF v_cdi_ate >= fim - 5 AND EXISTS (SELECT 1 FROM financas.cdi_diario c WHERE c.data <= inicio + 5) THEN
    ganho_cdi := v0 * (financas.cdi_fator(inicio, fim) - 1) + vc;
  END IF;
  RETURN NEXT;
END $$;

-- Recebe a carteira de uma fonte: [{"id","grupo","nome","bruto","liquido","data"}]. Não contabiliza nada.
CREATE FUNCTION financas.registrar_posicoes(p_familia uuid, p_fonte text, p_data date, p_itens jsonb)
RETURNS TABLE (situacao text, ativo text, detalhe text, valor numeric)
LANGUAGE plpgsql SET search_path = '' AS $$
#variable_conflict use_column
DECLARE a record;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);
  CREATE TEMP TABLE IF NOT EXISTS _itens_pos (id text PRIMARY KEY, grupo text, nome text, bruto numeric, liquido numeric,
                                              dt date, ativo_id uuid, antes numeric) ON COMMIT DROP;
  TRUNCATE pg_temp._itens_pos;
  INSERT INTO pg_temp._itens_pos
  SELECT e->>'id', e->>'grupo', e->>'nome', (e->>'bruto')::numeric, (e->>'liquido')::numeric,
         least(coalesce((e->>'data')::date, p_data), p_data),
         coalesce(x.ativo_id, g.id), coalesce(x.ultimo_bruto, 0)
    FROM jsonb_array_elements(p_itens) e
    LEFT JOIN financas.ativos_externos x ON x.familia_id = p_familia AND x.fonte = p_fonte AND x.id_externo = e->>'id'
    LEFT JOIN financas.ativos g ON g.familia_id = p_familia AND g.grupo_externo = e->>'grupo';

  -- Papel que nunca teve saldo atual e veio com data parada (já resgatado): fora da conta
  RETURN QUERY SELECT 'ignorado_antigo', NULL::text, i.nome || ' (' || to_char(i.dt, 'DD/MM/YYYY') || ')', i.bruto
    FROM pg_temp._itens_pos i WHERE i.bruto > 0 AND i.dt < p_data - 7 AND i.antes = 0;
  DELETE FROM pg_temp._itens_pos i WHERE i.antes = 0 AND (i.bruto = 0 OR i.dt < p_data - 7);

  RETURN QUERY SELECT 'sem_cadastro', NULL::text, i.nome || ' [' || i.id || ']', i.bruto
    FROM pg_temp._itens_pos i WHERE i.ativo_id IS NULL;

  FOR a IN SELECT t.id, t.nome,
                  EXISTS (SELECT 1 FROM financas.ativos_externos x WHERE x.ativo_id = t.id AND x.fonte = p_fonte AND x.ultimo_bruto > 0
                            AND NOT EXISTS (SELECT 1 FROM pg_temp._itens_pos i WHERE i.id = x.id_externo)) AS falta,
                  (SELECT bool_or(i.bruto > 0 AND i.dt < p_data - 7) FROM pg_temp._itens_pos i WHERE i.ativo_id = t.id) AS parado,
                  (SELECT sum(i.bruto) FROM pg_temp._itens_pos i WHERE i.ativo_id = t.id) AS bruto,
                  (SELECT CASE WHEN count(i.liquido) = count(*) THEN sum(i.liquido) END FROM pg_temp._itens_pos i WHERE i.ativo_id = t.id) AS liquido,
                  coalesce((SELECT max(i.dt) FROM pg_temp._itens_pos i WHERE i.ativo_id = t.id AND i.bruto > 0), p_data) AS dt
             FROM financas.ativos t
            WHERE t.familia_id = p_familia AND t.ativo
              AND (EXISTS (SELECT 1 FROM pg_temp._itens_pos i WHERE i.ativo_id = t.id)
                OR EXISTS (SELECT 1 FROM financas.ativos_externos x WHERE x.ativo_id = t.id AND x.fonte = p_fonte AND x.ultimo_bruto > 0))
  LOOP
    IF a.falta OR a.parado THEN
      -- Lista cortada ou banco sem atualizar: não grava, para não virar uma perda falsa
      situacao := CASE WHEN a.falta THEN 'incompleto' ELSE 'desatualizado' END;
      ativo := a.nome; detalhe := 'posição não gravada'; valor := a.bruto; RETURN NEXT; CONTINUE;
    END IF;
    INSERT INTO financas.posicoes (familia_id, ativo_id, data, valor_bruto, valor_liquido, fonte)
    VALUES (p_familia, a.id, a.dt, a.bruto, a.liquido, p_fonte)
    ON CONFLICT (ativo_id, data) DO UPDATE SET valor_bruto = EXCLUDED.valor_bruto, valor_liquido = EXCLUDED.valor_liquido,
                                               fonte = EXCLUDED.fonte
      WHERE financas.posicoes.lancamento_id IS NULL;  -- posição que já gerou lançamento não muda
    INSERT INTO financas.ativos_externos (familia_id, fonte, id_externo, ativo_id, nome, ultimo_bruto, ultima_data)
    SELECT p_familia, p_fonte, i.id, i.ativo_id, i.nome, i.bruto, i.dt FROM pg_temp._itens_pos i WHERE i.ativo_id = a.id
    ON CONFLICT (familia_id, fonte, id_externo) DO UPDATE
      SET ativo_id = EXCLUDED.ativo_id, nome = EXCLUDED.nome, ultimo_bruto = EXCLUDED.ultimo_bruto, ultima_data = EXCLUDED.ultima_data;
    situacao := 'gravado'; ativo := a.nome; detalhe := to_char(a.dt, 'DD/MM/YYYY'); valor := a.bruto; RETURN NEXT;
  END LOOP;

  INSERT INTO financas.ativos_externos (familia_id, fonte, id_externo, nome, ultimo_bruto, ultima_data)
  SELECT p_familia, p_fonte, i.id, i.nome, i.bruto, i.dt FROM pg_temp._itens_pos i WHERE i.ativo_id IS NULL
  ON CONFLICT (familia_id, fonte, id_externo) DO UPDATE
    SET nome = EXCLUDED.nome, ultimo_bruto = EXCLUDED.ultimo_bruto, ultima_data = EXCLUDED.ultima_data;
END $$;

-- Lança o rendimento do mês (D investimento / C 4.02.1.01) pela última posição do mês. Pode repetir sem duplicar.
-- Só service_role executa (SECURITY DEFINER, como upsert_cdi).
-- Variação acima de 5% do saldo não é lançada sem p_confirmar (sinal de aplicação não registrada).
CREATE FUNCTION financas.lancar_rendimentos(p_familia uuid, p_mes date, p_confirmar boolean DEFAULT false, p_ativo uuid DEFAULT NULL)
RETURNS TABLE (situacao text, ativo text, valor numeric, lancamento_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
#variable_conflict use_column
DECLARE a record; v_ini date := date_trunc('month', p_mes)::date; v_fim date; v_saldo numeric; v_l uuid; v_rend uuid;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);
  v_fim := (v_ini + interval '1 month - 1 day')::date;
  IF v_fim >= financas.hoje() THEN RAISE EXCEPTION 'O mês % ainda não terminou', to_char(v_ini, 'MM/YYYY'); END IF;
  v_rend := financas.conta_codigo(p_familia, '4.02.1.01');
  FOR a IN SELECT t.id, t.nome, t.conta_id, x.id AS pos_id, x.data, x.valor_bruto
             FROM financas.ativos t
             JOIN LATERAL (SELECT * FROM financas.posicoes p WHERE p.ativo_id = t.id AND p.data BETWEEN v_ini AND v_fim
                            ORDER BY p.data DESC LIMIT 1) x ON true
            WHERE t.familia_id = p_familia AND (p_ativo IS NULL OR t.id = p_ativo)
              AND NOT EXISTS (SELECT 1 FROM financas.posicoes p WHERE p.ativo_id = t.id AND p.data BETWEEN v_ini AND v_fim AND p.lancamento_id IS NOT NULL)
            ORDER BY t.nome
  LOOP
    ativo := a.nome; lancamento_id := NULL;
    -- Rendimentos já lançados até o fim do mês contam, mesmo com data posterior à posição
    SELECT coalesce(sum(CASE WHEN m.data <= a.data THEN m.fluxo + m.rendimento ELSE m.rendimento END), 0) INTO v_saldo
      FROM financas._movimentos_ativo(a.id) m WHERE m.data <= v_fim;
    valor := a.valor_bruto - v_saldo;
    IF valor = 0 THEN situacao := 'sem_variacao'; RETURN NEXT; CONTINUE; END IF;
    IF abs(valor) > greatest(abs(v_saldo) * 0.05, 5) AND NOT p_confirmar THEN situacao := 'conferir'; RETURN NEXT; CONTINUE; END IF;
    INSERT INTO financas.lancamentos (familia_id, tipo, data_competencia, data_pagamento, descricao)
    VALUES (p_familia, 'investimento', v_fim, NULL, 'Rendimento ' || a.nome || ' — ' || to_char(v_ini, 'MM/YYYY'))
    RETURNING id INTO v_l;
    INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito) VALUES
      (v_l, p_familia, a.conta_id, greatest(valor, 0), greatest(-valor, 0)),
      (v_l, p_familia, v_rend,     greatest(-valor, 0), greatest(valor, 0));
    UPDATE financas.posicoes SET lancamento_id = v_l WHERE id = a.pos_id;
    situacao := 'lancado'; lancamento_id := v_l; RETURN NEXT;
  END LOOP;
END $$;

-- Uma linha por ativo e período ('mes','12m','inicio') + a carteira (ativo_id nulo; só o que se compara ao CDI)
CREATE FUNCTION financas.investimentos_tela(p_familia uuid, p_data date)
RETURNS TABLE (ativo_id uuid, nome text, tipo text, emissor text, indexador text, taxa_contratada numeric, vencimento date,
               acompanha_cdi boolean, posicao_em date, valor_bruto numeric, impostos numeric, valor_liquido numeric,
               periodo text, inicio date, fim date, ganho numeric, retorno numeric, ganho_cdi numeric, pct_cdi numeric,
               cdi_ate date, sem_cadastro int)
LANGUAGE sql STABLE SET search_path = '' SET statement_timeout = '25s' AS $$
  WITH a AS MATERIALIZED (
    SELECT t.*, x.data AS pos_em, financas._valor_ativo(t.id, p_data) AS bruto,
           CASE WHEN t.regime_ir = 'isento' THEN 0 ELSE x.valor_bruto - x.valor_liquido END AS imp
      FROM financas.ativos t
      LEFT JOIN LATERAL (SELECT * FROM financas.posicoes p WHERE p.ativo_id = t.id AND p.data <= p_data ORDER BY p.data DESC LIMIT 1) x ON true
     WHERE t.familia_id = p_familia AND t.ativo
  ), per(periodo, ini) AS (
    VALUES ('mes', (date_trunc('month', p_data) - interval '1 day')::date), ('12m', (p_data - interval '12 months')::date), ('inicio', '1900-01-01'::date)
  ), d AS MATERIALIZED (
    SELECT a.id, per.periodo, r.* FROM a CROSS JOIN per LEFT JOIN LATERAL financas._desempenho_ativo(a.id, per.ini, p_data) r ON true
  ), g AS (
    SELECT max(c.data) AS cdi_ate, (SELECT count(*)::int FROM financas.ativos_externos e
                                     WHERE e.familia_id = p_familia AND e.ativo_id IS NULL AND e.ultimo_bruto > 0) AS pend
      FROM financas.cdi_diario c
  )
  SELECT a.id, a.nome, a.tipo, a.emissor, a.indexador, a.taxa_contratada, a.vencimento, a.acompanha_cdi, a.pos_em,
         a.bruto, a.imp, a.bruto - a.imp, d.periodo, d.inicio, d.fim, d.ganho,
         CASE WHEN d.capital_dias > 0 THEN d.ganho * (d.fim - d.inicio) / d.capital_dias END,
         d.ganho_cdi, CASE WHEN d.ganho_cdi > 0 THEN d.ganho / d.ganho_cdi * 100 END, g.cdi_ate, g.pend
    FROM a JOIN d ON d.id = a.id CROSS JOIN g
  UNION ALL
  SELECT NULL, 'Carteira', NULL, NULL, NULL, NULL, NULL, true, min(a.pos_em), sum(a.bruto), sum(coalesce(a.imp, 0)),
         sum(a.bruto) - sum(coalesce(a.imp, 0)), d.periodo, min(d.inicio), max(d.fim), sum(d.ganho),
         CASE WHEN sum(d.capital_dias) > 0 THEN sum(d.ganho) * (max(d.fim) - min(d.inicio)) / sum(d.capital_dias) END,
         CASE WHEN count(d.ganho_cdi) = count(d.ganho) THEN sum(d.ganho_cdi) END,
         CASE WHEN count(d.ganho_cdi) = count(d.ganho) AND sum(d.ganho_cdi) > 0 THEN sum(d.ganho) / sum(d.ganho_cdi) * 100 END,
         max(g.cdi_ate), max(g.pend)
    FROM a JOIN d ON d.id = a.id CROSS JOIN g WHERE a.acompanha_cdi GROUP BY d.periodo;
$$;

-- Gráfico: ganho acumulado da carteira × o mesmo dinheiro no CDI, nas datas com posição e nos fins de mês
CREATE FUNCTION financas.investimentos_serie(p_familia uuid, p_inicio date, p_fim date)
RETURNS TABLE (data date, valor_bruto numeric, ganho numeric, ganho_cdi numeric)
LANGUAGE sql STABLE SET search_path = '' SET statement_timeout = '25s' AS $$
  WITH a AS (SELECT id FROM financas.ativos WHERE familia_id = p_familia AND ativo AND acompanha_cdi),
  dias AS (
    SELECT p.data AS dt FROM financas.posicoes p JOIN a ON a.id = p.ativo_id WHERE p.data BETWEEN p_inicio AND p_fim
    UNION
    SELECT (m + interval '1 month - 1 day')::date FROM generate_series(date_trunc('month', p_inicio), p_fim, interval '1 month') m
     WHERE (m + interval '1 month - 1 day')::date <= p_fim
  )
  SELECT dias.dt, sum(financas._valor_ativo(a.id, dias.dt)), sum(coalesce(r.ganho, 0)),
         CASE WHEN count(r.ganho_cdi) = count(r.ganho) THEN sum(coalesce(r.ganho_cdi, 0)) END
    FROM dias CROSS JOIN a LEFT JOIN LATERAL financas._desempenho_ativo(a.id, p_inicio, dias.dt) r ON true
   GROUP BY dias.dt HAVING count(r.ganho) > 0 ORDER BY dias.dt;
$$;

REVOKE EXECUTE ON FUNCTION financas._movimentos_ativo(uuid), financas._valor_ativo(uuid, date), financas._desempenho_ativo(uuid, date, date),
  financas.registrar_posicoes(uuid, text, date, jsonb), financas.lancar_rendimentos(uuid, date, boolean, uuid),
  financas.investimentos_tela(uuid, date), financas.investimentos_serie(uuid, date, date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION financas._movimentos_ativo(uuid), financas._valor_ativo(uuid, date), financas._desempenho_ativo(uuid, date, date),
  financas.investimentos_tela(uuid, date), financas.investimentos_serie(uuid, date, date) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION financas.registrar_posicoes(uuid, text, date, jsonb), financas.lancar_rendimentos(uuid, date, boolean, uuid) TO service_role;
