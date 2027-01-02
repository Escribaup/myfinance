-- =============================================================================
-- Finanças Julio — 0027 · Imposto por investimento (ISSUE-28, parte 2)
--
-- Acrescenta 5 colunas em ativos_externos (dados de compra de cada aplicação), faz registrar_posicoes
-- gravá-las e cria impostos_aplicacoes (só leitura). Não grava lançamentos nem muda saldos.
--
-- Base legal: a mesma da 0026 (financas.regras_ir_investimento). RDB segue a regra do CDB.
-- Fundos e cripto não têm cálculo: a tela mostra só o imposto informado pelo banco.
-- Centavos do imposto são truncados, como fazem Itaú e Nubank.
--
-- DOWN (perde só os dados de compra, que o banco reenvia):
--   DROP FUNCTION financas.impostos_aplicacoes(uuid, date);
--   REVOKE SELECT ON financas.iof_regressivo FROM service_role;
--   CREATE OR REPLACE FUNCTION financas.registrar_posicoes(p_familia uuid, p_fonte text, p_data date, p_itens jsonb)
--   RETURNS TABLE (situacao text, ativo text, detalhe text, valor numeric)
--   LANGUAGE plpgsql SET search_path = '' AS $$
--   #variable_conflict use_column
--   DECLARE a record;
--   BEGIN
--     PERFORM set_config('financas.rpc', 'on', true);
--     CREATE TEMP TABLE IF NOT EXISTS _itens_pos (id text PRIMARY KEY, grupo text, nome text, bruto numeric, liquido numeric,
--                                                 dt date, ativo_id uuid, antes numeric) ON COMMIT DROP;
--     TRUNCATE pg_temp._itens_pos;
--     INSERT INTO pg_temp._itens_pos
--     SELECT e->>'id', e->>'grupo', e->>'nome', (e->>'bruto')::numeric, (e->>'liquido')::numeric,
--            least(coalesce((e->>'data')::date, p_data), p_data),
--            coalesce(x.ativo_id, g.id), coalesce(x.ultimo_bruto, 0)
--       FROM jsonb_array_elements(p_itens) e
--       LEFT JOIN financas.ativos_externos x ON x.familia_id = p_familia AND x.fonte = p_fonte AND x.id_externo = e->>'id'
--       LEFT JOIN financas.ativos g ON g.familia_id = p_familia AND g.grupo_externo = e->>'grupo';
--   
--     -- Papel que nunca teve saldo atual e veio com data parada (já resgatado): fora da conta
--     RETURN QUERY SELECT 'ignorado_antigo', NULL::text, i.nome || ' (' || to_char(i.dt, 'DD/MM/YYYY') || ')', i.bruto
--       FROM pg_temp._itens_pos i WHERE i.bruto > 0 AND i.dt < p_data - 7 AND i.antes = 0;
--     DELETE FROM pg_temp._itens_pos i WHERE i.antes = 0 AND (i.bruto = 0 OR i.dt < p_data - 7);
--   
--     RETURN QUERY SELECT 'sem_cadastro', NULL::text, i.nome || ' [' || i.id || ']', i.bruto
--       FROM pg_temp._itens_pos i WHERE i.ativo_id IS NULL;
--   
--     FOR a IN SELECT t.id, t.nome,
--                     EXISTS (SELECT 1 FROM financas.ativos_externos x WHERE x.ativo_id = t.id AND x.fonte = p_fonte AND x.ultimo_bruto > 0
--                               AND NOT EXISTS (SELECT 1 FROM pg_temp._itens_pos i WHERE i.id = x.id_externo)) AS falta,
--                     (SELECT bool_or(i.bruto > 0 AND i.dt < p_data - 7) FROM pg_temp._itens_pos i WHERE i.ativo_id = t.id) AS parado,
--                     (SELECT sum(i.bruto) FROM pg_temp._itens_pos i WHERE i.ativo_id = t.id) AS bruto,
--                     (SELECT CASE WHEN count(i.liquido) = count(*) THEN sum(i.liquido) END FROM pg_temp._itens_pos i WHERE i.ativo_id = t.id) AS liquido,
--                     coalesce((SELECT max(i.dt) FROM pg_temp._itens_pos i WHERE i.ativo_id = t.id AND i.bruto > 0), p_data) AS dt
--                FROM financas.ativos t
--               WHERE t.familia_id = p_familia AND t.ativo
--                 AND (EXISTS (SELECT 1 FROM pg_temp._itens_pos i WHERE i.ativo_id = t.id)
--                   OR EXISTS (SELECT 1 FROM financas.ativos_externos x WHERE x.ativo_id = t.id AND x.fonte = p_fonte AND x.ultimo_bruto > 0))
--     LOOP
--       IF a.falta OR a.parado THEN
--         -- Lista cortada ou banco sem atualizar: não grava, para não virar uma perda falsa
--         situacao := CASE WHEN a.falta THEN 'incompleto' ELSE 'desatualizado' END;
--         ativo := a.nome; detalhe := 'posição não gravada'; valor := a.bruto; RETURN NEXT; CONTINUE;
--       END IF;
--       INSERT INTO financas.posicoes (familia_id, ativo_id, data, valor_bruto, valor_liquido, fonte)
--       VALUES (p_familia, a.id, a.dt, a.bruto, a.liquido, p_fonte)
--       ON CONFLICT (ativo_id, data) DO UPDATE SET valor_bruto = EXCLUDED.valor_bruto, valor_liquido = EXCLUDED.valor_liquido,
--                                                  fonte = EXCLUDED.fonte
--         WHERE financas.posicoes.lancamento_id IS NULL;  -- posição que já gerou lançamento não muda
--       INSERT INTO financas.ativos_externos (familia_id, fonte, id_externo, ativo_id, nome, ultimo_bruto, ultima_data)
--       SELECT p_familia, p_fonte, i.id, i.ativo_id, i.nome, i.bruto, i.dt FROM pg_temp._itens_pos i WHERE i.ativo_id = a.id
--       ON CONFLICT (familia_id, fonte, id_externo) DO UPDATE
--         SET ativo_id = EXCLUDED.ativo_id, nome = EXCLUDED.nome, ultimo_bruto = EXCLUDED.ultimo_bruto, ultima_data = EXCLUDED.ultima_data;
--       situacao := 'gravado'; ativo := a.nome; detalhe := to_char(a.dt, 'DD/MM/YYYY'); valor := a.bruto; RETURN NEXT;
--     END LOOP;
--   
--     INSERT INTO financas.ativos_externos (familia_id, fonte, id_externo, nome, ultimo_bruto, ultima_data)
--     SELECT p_familia, p_fonte, i.id, i.nome, i.bruto, i.dt FROM pg_temp._itens_pos i WHERE i.ativo_id IS NULL
--     ON CONFLICT (familia_id, fonte, id_externo) DO UPDATE
--       SET nome = EXCLUDED.nome, ultimo_bruto = EXCLUDED.ultimo_bruto, ultima_data = EXCLUDED.ultima_data;
--   END $$;
--   ALTER TABLE financas.ativos_externos DROP COLUMN data_compra, DROP COLUMN data_emissao, DROP COLUMN vencimento,
--     DROP COLUMN valor_compra, DROP COLUMN liquido_banco;
-- =============================================================================

ALTER TABLE financas.ativos_externos
  ADD COLUMN data_compra   date,
  ADD COLUMN data_emissao  date,
  ADD COLUMN vencimento    date,
  ADD COLUMN valor_compra  numeric(14,2),   -- custo do que resta aplicado (quantidade × preço de compra)
  ADD COLUMN liquido_banco numeric(14,2);

-- Igual à 0024, mais os campos opcionais de cada item: compra, emissao, vencimento (datas) e aplicado (valor)
CREATE OR REPLACE FUNCTION financas.registrar_posicoes(p_familia uuid, p_fonte text, p_data date, p_itens jsonb)
RETURNS TABLE (situacao text, ativo text, detalhe text, valor numeric)
LANGUAGE plpgsql SET search_path = '' AS $$
#variable_conflict use_column
DECLARE a record;
BEGIN
  PERFORM set_config('financas.rpc', 'on', true);
  CREATE TEMP TABLE IF NOT EXISTS _itens_pos (id text PRIMARY KEY, grupo text, nome text, bruto numeric, liquido numeric,
                                              dt date, ativo_id uuid, antes numeric,
                                              compra date, emissao date, venc date, aplicado numeric) ON COMMIT DROP;
  TRUNCATE pg_temp._itens_pos;
  INSERT INTO pg_temp._itens_pos
  SELECT e->>'id', e->>'grupo', e->>'nome', (e->>'bruto')::numeric, (e->>'liquido')::numeric,
         least(coalesce((e->>'data')::date, p_data), p_data),
         coalesce(x.ativo_id, g.id), coalesce(x.ultimo_bruto, 0),
         (e->>'compra')::date, (e->>'emissao')::date, (e->>'vencimento')::date, round((e->>'aplicado')::numeric, 2)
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
    INSERT INTO financas.ativos_externos (familia_id, fonte, id_externo, ativo_id, nome, ultimo_bruto, ultima_data, liquido_banco, data_compra, data_emissao, vencimento, valor_compra)
    SELECT p_familia, p_fonte, i.id, i.ativo_id, i.nome, i.bruto, i.dt, i.liquido, i.compra, i.emissao, i.venc, i.aplicado FROM pg_temp._itens_pos i WHERE i.ativo_id = a.id
    ON CONFLICT (familia_id, fonte, id_externo) DO UPDATE
      SET ativo_id = EXCLUDED.ativo_id, nome = EXCLUDED.nome, ultimo_bruto = EXCLUDED.ultimo_bruto, ultima_data = EXCLUDED.ultima_data, liquido_banco = EXCLUDED.liquido_banco,
          -- dado de compra que não veio hoje não apaga o que já se sabia
          data_compra = coalesce(EXCLUDED.data_compra, ativos_externos.data_compra), data_emissao = coalesce(EXCLUDED.data_emissao, ativos_externos.data_emissao),
          vencimento = coalesce(EXCLUDED.vencimento, ativos_externos.vencimento), valor_compra = coalesce(EXCLUDED.valor_compra, ativos_externos.valor_compra);
    situacao := 'gravado'; ativo := a.nome; detalhe := to_char(a.dt, 'DD/MM/YYYY'); valor := a.bruto; RETURN NEXT;
  END LOOP;

  INSERT INTO financas.ativos_externos (familia_id, fonte, id_externo, nome, ultimo_bruto, ultima_data, liquido_banco, data_compra, data_emissao, vencimento, valor_compra)
  SELECT p_familia, p_fonte, i.id, i.nome, i.bruto, i.dt, i.liquido, i.compra, i.emissao, i.venc, i.aplicado FROM pg_temp._itens_pos i WHERE i.ativo_id IS NULL
  ON CONFLICT (familia_id, fonte, id_externo) DO UPDATE
    SET nome = EXCLUDED.nome, ultimo_bruto = EXCLUDED.ultimo_bruto, ultima_data = EXCLUDED.ultima_data, liquido_banco = EXCLUDED.liquido_banco,
          -- dado de compra que não veio hoje não apaga o que já se sabia
          data_compra = coalesce(EXCLUDED.data_compra, ativos_externos.data_compra), data_emissao = coalesce(EXCLUDED.data_emissao, ativos_externos.data_emissao),
          vencimento = coalesce(EXCLUDED.vencimento, ativos_externos.vencimento), valor_compra = coalesce(EXCLUDED.valor_compra, ativos_externos.valor_compra);
END $$;

-- Uma linha por aplicação com saldo. Alíquotas na data pedida; a conferência com o banco usa a data da posição.
CREATE FUNCTION financas.impostos_aplicacoes(p_familia uuid, p_data date DEFAULT NULL)
RETURNS TABLE (ativo_id uuid, ativo text, tipo text, aplicacao text, posicao_em date, data_compra date, dias integer,
  valor_compra numeric, valor_bruto numeric, ganho numeric, aliquota_iof numeric, iof numeric, iof_zera_em date,
  aliquota_ir numeric, ir numeric, imposto numeric, imposto_banco numeric, confere boolean,
  proxima_aliquota numeric, proxima_queda date, economia_espera numeric,
  vencimento date, aliquota_vencimento numeric, isento boolean, base_legal text, situacao text)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH x AS (
    SELECT e.*, a.nome AS anome, a.tipo AS atipo, coalesce(p_data, financas.hoje()) AS hoje,
           CASE a.tipo WHEN 'rdb' THEN 'cdb' ELSE a.tipo END AS rtipo,
           coalesce(e.data_emissao, e.data_compra) AS emissao, e.ultimo_bruto - e.valor_compra AS g
      FROM financas.ativos_externos e JOIN financas.ativos a ON a.id = e.ativo_id
     WHERE e.familia_id = p_familia AND a.ativo AND e.ultimo_bruto > 0
  ), r AS (
    SELECT x.*, x.hoje - x.data_compra AS d, t.ir AS t_ir, t.iof AS t_iof, t.base_legal AS lei, b.ir AS b_ir, b.iof AS b_iof,
           v.ir AS v_ir, n.dia, q.ir AS q_ir, greatest(x.g, 0) AS gt
      FROM x
      LEFT JOIN LATERAL financas._regra_ir(x.rtipo, x.emissao, x.hoje - x.data_compra) t ON x.g IS NOT NULL
      LEFT JOIN LATERAL financas._regra_ir(x.rtipo, x.emissao, x.ultima_data - x.data_compra) b ON x.g IS NOT NULL
      LEFT JOIN LATERAL financas._regra_ir(x.rtipo, x.emissao, x.vencimento - x.data_compra) v ON x.g IS NOT NULL AND x.vencimento IS NOT NULL
      -- Primeiro dia de cada faixa da tabela regressiva; só vale se a alíquota cair mesmo e antes do vencimento
      LEFT JOIN LATERAL (SELECT min(k) AS dia FROM unnest(ARRAY[181, 361, 721]) k WHERE k > x.hoje - x.data_compra) n ON true
      LEFT JOIN LATERAL financas._regra_ir(x.rtipo, x.emissao, n.dia) q ON n.dia IS NOT NULL
  ), c AS (
    SELECT r.*, trunc(gt * t_iof, 2) AS c_iof, trunc((gt - trunc(gt * t_iof, 2)) * t_ir, 2) AS c_ir,
           trunc(gt * b_iof, 2) + trunc((gt - trunc(gt * b_iof, 2)) * b_ir, 2) AS c_banco,
           q_ir < t_ir AND (vencimento IS NULL OR data_compra + dia <= vencimento) AS cai
      FROM r
  )
  SELECT c.ativo_id, anome, atipo, c.nome, ultima_data, c.data_compra, d, c.valor_compra, ultimo_bruto, g,
         t_iof * 100, c_iof, CASE WHEN t_iof > 0 THEN c.data_compra + 30 END, t_ir * 100, c_ir, c_iof + c_ir,
         ultimo_bruto - liquido_banco, abs(c_banco - (ultimo_bruto - liquido_banco)) <= 0.50,
         CASE WHEN cai THEN q_ir * 100 END, CASE WHEN cai THEN c.data_compra + dia END, CASE WHEN cai THEN trunc(gt * (t_ir - q_ir), 2) END,
         c.vencimento, v_ir * 100, t_ir = 0, lei,
         CASE WHEN t_ir IS NOT NULL THEN 'calculado' WHEN rtipo IN (SELECT i.tipo FROM financas.regras_ir_investimento i) THEN 'sem_dados_compra' ELSE 'so_banco' END
    FROM c ORDER BY anome, c.data_compra, c.nome, c.id_externo;
$$;

REVOKE EXECUTE ON FUNCTION financas.impostos_aplicacoes(uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION financas.impostos_aplicacoes(uuid, date) TO authenticated, service_role;
-- A tabela do IOF é pública por lei; sem isto o service_role não consegue usar _regra_ir
GRANT SELECT ON financas.iof_regressivo TO service_role;
