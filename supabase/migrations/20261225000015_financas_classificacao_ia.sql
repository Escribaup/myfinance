-- =============================================================================
-- Finanças Julio — 0015 · Classificação automática com histórico, JEV e pesquisa
--
-- Ordem: regra > histórico firme > JEV > JEV + pesquisa do fornecedor > revisão.
--   • chave_fornecedor / mesmo_fornecedor: reconhecem o mesmo fornecedor escrito
--     de formas diferentes (cidade colada, parcelas, prefixo do Pix, nome cortado)
--   • histórico firme: N usos revisados (padrão 3), todos na mesma conta → direto
--   • ia_montar / ia_fila / ia_registrar: usadas pelo fluxo do n8n (service_role)
--   • ia_limiar NULL = modo sombra: tudo o que vem do JEV fica para revisão
--   • nome de pessoa física e documentos não saem do banco (ver _ia_protegido)
--
-- DOWN (manual):
--   DROP VIEW financas.v_ia_calibracao, financas.v_ia_sugestoes;
--   DROP FUNCTION financas.reavaliar_pendentes(uuid), financas.ia_guardar_fornecedor(uuid,text,text,text,boolean),
--     financas.ia_registrar(uuid,text,jsonb,text,boolean), financas.ia_fila(uuid,text,int,boolean),
--     financas.ia_montar(uuid,boolean,boolean), financas._ia_texto(text), financas._ia_protegido(uuid,text,jsonb), financas._ia_pessoa(text,jsonb);
--   recriar sugerir_conta (0010) e _of_categorizar (0010);
--   DROP FUNCTION financas.historico_firme(uuid,text), financas._ia_sem_conferencia(uuid), financas.mesmo_fornecedor(text,text), financas.chave_fornecedor(text);
--   DROP TABLE financas.classificacoes_ia, financas.fornecedores_info;
--   ALTER TABLE financas.config_familia DROP COLUMN ia_limiar, DROP COLUMN ia_min_historico, DROP COLUMN ia_bloqueados;
-- Nenhum lançamento existente é alterado por esta migration.
-- =============================================================================

ALTER TABLE financas.config_familia
  ADD COLUMN ia_limiar numeric(4,3) CHECK (ia_limiar > 0 AND ia_limiar <= 1),
  ADD COLUMN ia_min_historico int NOT NULL DEFAULT 3 CHECK (ia_min_historico >= 2),
  ADD COLUMN ia_bloqueados text[] NOT NULL DEFAULT '{}';   -- nomes que não podem sair do banco (texto normalizado)

-- ---------------------------------------------------------------------------
-- Tabelas
-- ---------------------------------------------------------------------------
CREATE TABLE financas.fornecedores_info (
  familia_id    uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  chave         text NOT NULL,
  encontrado    boolean NOT NULL,
  resumo        text,
  fonte         text,
  pesquisado_em timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (familia_id, chave)
);

CREATE TABLE financas.classificacoes_ia (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id    uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  lancamento_id uuid NOT NULL REFERENCES financas.lancamentos(id) ON DELETE CASCADE,
  teste         boolean NOT NULL DEFAULT false,
  etapa         text NOT NULL CHECK (etapa IN ('jev','jev_web')),
  acao          text NOT NULL CHECK (acao IN ('automatico','revisar','pesquisar','ignorado','erro','teste')),
  conta_id      uuid REFERENCES financas.contas(id),
  probabilidade numeric(4,3),
  alternativas  jsonb NOT NULL DEFAULT '[]',
  motivo        text,
  modelo        text,
  erro          text,
  created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON financas.classificacoes_ia(lancamento_id, teste, etapa);

ALTER TABLE financas.fornecedores_info ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.classificacoes_ia ENABLE ROW LEVEL SECURITY;
CREATE POLICY fornecedores_info_sel ON financas.fornecedores_info FOR SELECT TO authenticated USING (financas.eh_membro(familia_id));
CREATE POLICY classificacoes_ia_sel ON financas.classificacoes_ia FOR SELECT TO authenticated USING (financas.eh_membro(familia_id));
REVOKE ALL ON financas.fornecedores_info, financas.classificacoes_ia FROM anon, authenticated;
GRANT SELECT ON financas.fornecedores_info, financas.classificacoes_ia TO authenticated;
GRANT ALL ON financas.fornecedores_info, financas.classificacoes_ia TO service_role;

-- ---------------------------------------------------------------------------
-- Identidade do fornecedor
-- ---------------------------------------------------------------------------
CREATE FUNCTION financas.chave_fornecedor(p text)
RETURNS text LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
DECLARE v text := coalesce(p,''); v_dir text := ''; v_base text; v_n text;
BEGIN
  v := regexp_replace(v, '\s*\(\d{1,2}x\)\s*$', '');
  -- direção faz parte da identidade: pagar a alguém ≠ receber dele
  IF v ~* '^(pix enviado|pagamento de (pix|boleto)|transfer[eê]ncia enviada|sa[ií]da )' THEN v_dir := 'ENV:';
  ELSIF v ~* '^(pix recebido|transfer[eê]ncia recebida|recebimento )' THEN v_dir := 'REC:';
  END IF;
  v := regexp_replace(v, '^(pix enviado|pix recebido( de)?|pagamento de pix qr code|pagamento de boleto|transfer[eê]ncia enviada pelo pix|transfer[eê]ncia (enviada|recebida)|sa[ií]da|d[eé]bito autom[aá]tico( da| deb autor)?|compra d[eé]bito)\s*\|?\s*', '', 'i');
  v_n := financas.normalizar(v);
  v_base := regexp_replace(v_n, '\s*(CURITIBA|SAO PAULO|OSASCO|JOINVILLE|MORRETES|RIO DE JANEIRO|BELO HORIZONTE|PORTO ALEGRE|FLORIANOPOLIS|BRASILIA|CAMPINAS|BARUERI|SAO JOSE DOS PINHAIS)\s*(BRA?)?$', '');
  IF length(replace(v_base,' ','')) < 2 THEN v_base := v_n; END IF;
  v_base := replace(v_base, ' ', '');
  IF v_base = '' THEN RETURN ''; END IF;
  RETURN v_dir || v_base;
END $$;

-- Igual, ou um é o começo do outro (operadoras cortam o nome em ~22 letras).
-- Marketplaces ficam fora do prefixo: o vendedor muda.
CREATE FUNCTION financas.mesmo_fornecedor(a text, b text)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT a <> '' AND b <> '' AND (a = b OR (
    left(a,4) IN ('ENV:','REC:') = (left(b,4) IN ('ENV:','REC:'))
    AND least(length(regexp_replace(a,'^(ENV|REC):','')), length(regexp_replace(b,'^(ENV|REC):',''))) >= 12
    AND a !~ '^(ENV:|REC:)?(AMAZON|MERCADOLIVRE|MERCADOPAGO|SHOPEE|MAGALU)'
    AND (starts_with(a,b) OR starts_with(b,a))));
$$;

-- Lançado sozinho pela IA e ainda não corrigido por ninguém: não serve de exemplo
CREATE FUNCTION financas._ia_sem_conferencia(p_lancamento uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM financas.classificacoes_ia i
                  WHERE i.lancamento_id = p_lancamento AND NOT i.teste AND i.acao = 'automatico'
                    AND NOT EXISTS (SELECT 1 FROM financas.reclassificacoes rc
                                     WHERE rc.lancamento_id = p_lancamento AND rc.origem <> 'ia' AND rc.created_at >= i.created_at));
$$;

-- Conta usada em TODOS os lançamentos revisados do fornecedor (mínimo configurável).
-- Considera também contas transitórias: se o fornecedor tem usos mistos, não é firme.
CREATE FUNCTION financas.historico_firme(p_familia uuid, p_desc text)
RETURNS uuid LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH k AS (SELECT financas.chave_fornecedor(p_desc) AS chave),
  h AS (
    SELECT p.conta_id, l.id
      FROM k, financas.lancamentos l
      JOIN financas.partidas p ON p.lancamento_id = l.id
      JOIN financas.contas c ON c.id = p.conta_id
     WHERE l.familia_id = p_familia AND l.revisado AND NOT l.estornado
       AND l.tipo IN ('normal','compra_cartao','encargo_cartao')
       AND c.subtipo NOT IN ('disponivel','cartao')
       AND financas.mesmo_fornecedor(financas.chave_fornecedor(l.descricao), k.chave)
       AND NOT financas._ia_sem_conferencia(l.id)
  )
  SELECT min(h.conta_id::text)::uuid FROM h
  HAVING count(DISTINCT h.conta_id) = 1
     AND count(DISTINCT h.id) >= coalesce((SELECT ia_min_historico FROM financas.config_familia WHERE familia_id = p_familia), 3)
     AND NOT EXISTS (SELECT 1 FROM financas.contas c WHERE c.id = min(h.conta_id::text)::uuid AND c.codigo IN ('5.12.1.01','5.12.1.03'));
$$;

-- Sugestão (0010) com a identidade nova; o que a própria IA lançou não ganha peso extra
CREATE OR REPLACE FUNCTION financas.sugerir_conta(p_familia uuid, p_desc text, p_valor numeric DEFAULT NULL,
                                                  p_conta_fin uuid DEFAULT NULL)
RETURNS TABLE (conta_id uuid, origem text, regra_id uuid, confianca numeric, renomear_para text)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE r financas.regras; v_chave text := financas.chave_fornecedor(p_desc);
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
           (1.0 + CASE WHEN EXISTS (SELECT 1 FROM financas.reclassificacoes rc
                                     WHERE rc.partida_id = p.id AND rc.origem <> 'ia') THEN 2 ELSE 0 END)
           * exp(-(financas.hoje() - l.data_competencia) / 365.0) AS peso
      FROM financas.lancamentos l
      JOIN financas.partidas p ON p.lancamento_id = l.id
      JOIN financas.contas c ON c.id = p.conta_id
     WHERE l.familia_id = p_familia AND NOT l.estornado AND l.revisado
       AND l.tipo IN ('normal','compra_cartao','encargo_cartao')
       AND c.subtipo NOT IN ('disponivel','cartao','valores_receber','contas_pagar','patrimonio')
       AND c.codigo <> '5.12.1.01'
       AND financas.mesmo_fornecedor(financas.chave_fornecedor(l.descricao), v_chave)
  ), agg AS (
    SELECT h.conta_id, sum(h.peso) AS peso, sum(sum(h.peso)) OVER () AS total FROM hist h GROUP BY h.conta_id
  )
  SELECT a.conta_id, 'historico'::text, NULL::uuid, round(a.peso / a.total, 2), NULL::text
    FROM agg a ORDER BY a.peso DESC LIMIT 1;
END $$;

CREATE OR REPLACE FUNCTION financas._of_categorizar(p_familia uuid, p_desc text, p_valor numeric, p_conta_fin uuid,
                                                   p_categoria text, p_subcategoria text, p_usar_mapa boolean,
                                                   OUT conta_id uuid, OUT revisado boolean)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE s record; v_firme uuid;
BEGIN
  SELECT * INTO s FROM financas.sugerir_conta(p_familia, p_desc, p_valor, p_conta_fin) LIMIT 1;
  IF s.conta_id IS NOT NULL AND s.origem = 'regra' THEN
    conta_id := s.conta_id; revisado := true; RETURN;
  END IF;
  IF s.conta_id IS NOT NULL THEN
    v_firme := financas.historico_firme(p_familia, p_desc);
    IF v_firme = s.conta_id THEN conta_id := v_firme; revisado := true; RETURN; END IF;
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

-- ---------------------------------------------------------------------------
-- Privacidade
-- ---------------------------------------------------------------------------
-- Heurística conservadora: na dúvida trata como pessoa (o nome não sai do banco).
CREATE FUNCTION financas._ia_pessoa(p_desc text, p_dados jsonb)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
DECLARE v_tipo text := p_dados->'counterparty'->>'type'; v_n text; v_pj boolean; v_nomes text;
BEGIN
  IF v_tipo = 'INDIVIDUAL' THEN RETURN true; END IF;
  v_n := financas.normalizar(p_desc);
  IF v_n ~ 'SOCIEDADE INDIVIDUAL|\mMEI\M' THEN RETURN true; END IF;   -- razão social com nome de pessoa
  v_pj := v_n ~ '(LTDA|EIRELI|\mS A\M|\mSA\M|\mEPP\M|INSTITUTO|ASSOCIAC|SOCIEDADE|COMERCI|INDUSTRIA|RESTAURANT|LANCHONETE|PIZZA|MERCADO|FARMACIA|DROGARIA|POSTO |ESTACIONAMENT|PARKING|COLEGIO|ESCOLA|HOSPITAL|CLINICA|SALAO|LOJA|PANIFIC|PADARIA|CONFEIT|CENTRAL DE|SECRETARIA|DEPARTAMENTO|RECEITA FEDERAL|COPEL|SANEAMENTO|FIBRA|SERVICOS|EMBALAGEN|SORVETERIA|ASSADOS|CHAVEIRO|CARTORIO|TECNOLOGIA|EMPREENDIMENT|DISTRIBUI|TRANSPORT|MAT CONSTRUCAO|CACAU)';
  -- transferências: só empresa identificada sai
  IF p_desc ~* '^(pix|transfer|pagamento de pix|recebimento)' THEN
    RETURN NOT (v_pj OR coalesce(v_tipo = 'BUSINESS', false));
  END IF;
  IF v_pj THEN RETURN false; END IF;
  -- cartão: primeiro nome conhecido no começo (também colado: "NomeSobrenome")
  v_nomes := 'ADRIAN[AO]|ALESSANDR[AO]|ALEXANDRE|ALINE|ALISSON|AMANDA|ANA|ANDERSON|ANDRE|ANDREA|ANDREIA|ANGELA|ANTONI[AO]|ARTHUR|BEATRIZ|BRUN[AO]|CAMILA|CARLA|CARLOS|CAROLIN[AE]|CELIA|CESAR|CLAUDI[AO]|CRISTIAN[EO]|CRISTINA|DAIANE|DANIEL[AE]?|DANIELLE|DAVI|DEBORA|DIEGO|EDSON|EDUARD[AO]|ELAINE|ELIANE|ELISANGELA|EZEQUIEL|FABIAN[AO]|FABIO|FELIPE|FERNAND[AO]|FLAVI[AO]|FRANCISC[AO]|FRANKLIN|GABRIEL[AE]?|GERALDO|GILBERTO|GILMAR|GUILHERME|GUSTAVO|HELENA|HENRIQUE|IGOR|ISABEL[AE]?|ITAMARA|IVONETE|JAN|JANAINA|JAQUELINE|JEAN|JESSICA|JOANA|JOAO|JOAQUIM|JORGE|JOSE|JOSIANE|JULIAN[AO]|JULI[AO]|JULIO|KARINA|KATIA|LARISSA|LEANDRO|LEONARDO|LETICIA|LIDIA|LUAN[AO]?|LUCAS|LUCIAN[AO]|LUCIMARA|LUIS|LUIZ[AO]?|MANOEL[AO]?|MARCELO|MARCI[AO]|MARCOS?|MARIAN[AE]|MARIA|MARIO|MARLENE|MATEUS|MATHEUS|MAURICIO|MICHEL[E]?|MONICA|NATALIA|NELSON|OSVALDO|PATRICIA|PAUL[AO]|PEDRO|PRISCILA|RAFAEL[A]?|RAQUEL|REGINA|RENAN|RENAT[AO]|RICARDO|ROBERT[AO]|RODRIGO|ROGERIO|ROSANGELA|ROSELI|SAMANTHA|SANDER|SANDR[AO]|SERGIO|SILVI[AO]|SIMONE|SONIA|SUELI|TATIANE|TEREZA|THAINE|THIAGO|TIAGO|VALERIA|VANESSA|VERA|VICTOR|VINICIUS|VITOR|VIVIANE|WAGNER|WELLINGTON|WILLIAM';
  v_n := regexp_replace(v_n, '^(INFPAY|PAYGO|MP|PAG|PAGSEGURO|SUMUP|TON|IFD|DL)\s+', '');
  RETURN v_n ~ ('^(' || v_nomes || ')\M') OR (length(split_part(v_n,' ',1)) >= 10 AND p_desc ~ '[a-z][A-Z]' AND v_n ~ ('^(' || v_nomes || ')'));
END $$;

CREATE FUNCTION financas._ia_protegido(p_familia uuid, p_desc text, p_dados jsonb)
RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT financas._ia_pessoa(p_desc, coalesce(p_dados,'{}'))
      OR financas._ia_pessoa(coalesce(p_dados->'merchant'->>'merchant_name',''), '{}')
      OR EXISTS (SELECT 1 FROM financas.config_familia g, unnest(g.ia_bloqueados) b
                  WHERE g.familia_id = p_familia AND b <> ''
                    AND strpos(replace(financas.normalizar(p_desc),' ',''), replace(financas.normalizar(b),' ','')) > 0);
$$;

-- Texto que pode sair: sem parcelas e sem sequências longas de números (CPF, CNPJ, apólice)
CREATE FUNCTION financas._ia_texto(p text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT left(trim(regexp_replace(regexp_replace(regexp_replace(coalesce(p,''),
           '\s*\(\d{1,2}x\)\s*$', ''), '[0-9][0-9./-]{4,}', '', 'g'), '\s+', ' ', 'g')), 120);
$$;

-- ---------------------------------------------------------------------------
-- Pergunta ao JEV
--   p_teste: esconde todo o histórico do próprio fornecedor (mede "fornecedor novo")
-- ---------------------------------------------------------------------------
CREATE FUNCTION financas.ia_montar(p_lancamento uuid, p_web boolean DEFAULT false, p_teste boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE l financas.lancamentos; pt financas.partidas; v_dados jsonb; v_chave text; v_pessoa boolean;
        v_saida boolean; v_opcoes jsonb; v_hist jsonb; v_parecidos jsonb; v_info jsonb; v_state jsonb;
BEGIN
  SELECT * INTO l FROM financas.lancamentos WHERE id = p_lancamento;
  SELECT * INTO pt FROM financas.partidas WHERE id = financas.partida_categoria(p_lancamento);
  IF l.id IS NULL OR pt.id IS NULL THEN RETURN NULL; END IF;
  SELECT t.dados INTO v_dados FROM financas.transacoes_externas t WHERE t.lancamento_id = l.id ORDER BY t.data LIMIT 1;
  v_dados := coalesce(v_dados, '{}'); v_chave := financas.chave_fornecedor(l.descricao);
  v_pessoa := financas._ia_protegido(l.familia_id, l.descricao, v_dados);
  v_saida := pt.debito > 0 OR l.tipo = 'compra_cartao';   -- crédito no cartão é estorno de compra

  -- histórico revisado que pode ser mostrado (nunca nomes de pessoas)
  WITH h AS MATERIALIZED (
    SELECT c.id AS conta_id, c.codigo, c.nome, financas._ia_texto(l2.descricao) AS texto, l2.data_competencia,
           financas.mesmo_fornecedor(financas.chave_fornecedor(l2.descricao), v_chave) AS mesmo
      FROM financas.lancamentos l2
      JOIN financas.partidas p2 ON p2.id = financas.partida_categoria(l2.id)
      JOIN financas.contas c ON c.id = p2.conta_id
      LEFT JOIN LATERAL (SELECT t.dados FROM financas.transacoes_externas t WHERE t.lancamento_id = l2.id LIMIT 1) t ON true
     WHERE l2.familia_id = l.familia_id AND l2.id <> l.id AND l2.revisado AND NOT l2.estornado
       AND l2.tipo IN ('normal','compra_cartao') AND c.codigo NOT IN ('5.12.1.01','5.12.1.03')
       AND NOT financas._ia_protegido(l2.familia_id, l2.descricao, t.dados)
       AND NOT financas._ia_sem_conferencia(l2.id)
  ), visivel AS (SELECT * FROM h WHERE NOT (p_teste AND mesmo)
  ), ex AS (
    SELECT conta_id, string_agg(texto, '; ' ORDER BY n DESC, texto) AS exemplos FROM (
      SELECT conta_id, texto, count(*) AS n, row_number() OVER (PARTITION BY conta_id ORDER BY count(*) DESC, texto) AS rn
        FROM visivel GROUP BY 1,2) x WHERE rn <= 5 GROUP BY 1
  )
  SELECT (SELECT jsonb_object_agg('c' || replace(c.codigo,'.','_'),
                   g.nome || ' > ' || c.nome || coalesce(' (já usada para: ' || ex.exemplos || ')','')
                   || CASE WHEN c.codigo = '5.12.1.03' THEN ' (somente se nenhuma outra servir)' ELSE '' END ORDER BY c.codigo)
            FROM financas.contas c
            JOIN financas.contas g ON g.familia_id = c.familia_id AND g.codigo = regexp_replace(c.codigo, '\.[^.]+$', '')
            LEFT JOIN ex ON ex.conta_id = c.id
           WHERE c.familia_id = l.familia_id AND c.analitica
             AND CASE WHEN v_saida
                      THEN (c.classe = 'despesa' AND c.codigo NOT IN ('5.12.1.01','5.12.1.02','5.10.1.05','5.11.1.03'))
                           OR (c.subtipo = 'bens' AND c.codigo NOT IN ('1.2.2.01','1.2.2.02','1.2.2.07'))
                      ELSE c.classe = 'receita' END),
         (SELECT jsonb_agg(jsonb_build_object('conta', nome, 'vezes', n)) FROM
            (SELECT nome, count(*) AS n FROM visivel WHERE mesmo GROUP BY 1) y),
         (SELECT jsonb_agg(jsonb_build_object('descricao', texto, 'conta', nome)) FROM
            (SELECT DISTINCT texto, nome FROM visivel
              WHERE NOT mesmo AND NOT v_pessoa
                AND EXISTS (SELECT 1 FROM regexp_split_to_table(financas.normalizar(l.descricao),' ') w
                             WHERE length(w) >= 5 AND w NOT IN ('CURITIBA','PAULO','ENVIADO','RECEBIDO','TRANSFERENCIA','PAGAMENTO','ENVIADA','RECEBIDA','AUTOMATICO','DEBITO')
                               AND financas.normalizar(texto) LIKE '%' || w || '%') LIMIT 8) z)
    INTO v_opcoes, v_hist, v_parecidos;

  IF p_web THEN
    SELECT jsonb_build_object('resumo', f.resumo, 'fonte', f.fonte) INTO v_info
      FROM financas.fornecedores_info f WHERE f.familia_id = l.familia_id AND f.chave = v_chave AND f.encontrado;
  END IF;

  v_state := jsonb_strip_nulls(jsonb_build_object(
    'movimentacao', jsonb_build_object(
      'descricao', CASE WHEN v_pessoa THEN '[prestador ou vendedor pessoa física]' ELSE financas._ia_texto(l.descricao) END,
      'valor', pt.debito + pt.credito, 'data', l.data_competencia,
      'sentido', CASE WHEN pt.credito > 0 AND l.tipo = 'compra_cartao' THEN 'estorno de compra (use a conta do gasto original)' WHEN v_saida THEN 'saída (gasto)' ELSE 'entrada (recebimento)' END,
      'meio', CASE WHEN l.tipo = 'compra_cartao' THEN 'cartão de crédito' ELSE 'conta corrente' END,
      'categoria_do_banco', nullif(concat_ws(' / ', v_dados->>'category', v_dados->>'subcategory'), ''),
      'mcc', v_dados->>'mcc'),
    'historico_deste_fornecedor', CASE WHEN NOT v_pessoa THEN v_hist END,
    'fornecedores_parecidos', v_parecidos,
    'pesquisa_na_internet', v_info));

  RETURN jsonb_build_object('lancamento_id', l.id, 'chave', v_chave, 'pessoa', v_pessoa, 'corpo', jsonb_build_object(
    'model', 'jev-1.16.0', 'state', v_state,
    'questions', jsonb_build_object('conta', jsonb_build_object('type','choice','criteria', v_opcoes, 'instructions',
      'Finanças pessoais de uma família em Curitiba, Brasil. Escolha a conta que melhor classifica `state.movimentacao`.' || E'\n' ||
      '1) Se houver `state.historico_deste_fornecedor`, siga a conta mais usada, salvo se o valor ou a descrição indicar outra coisa.' || E'\n' ||
      '2) `state.pesquisa_na_internet`, quando existir, diz o que é o fornecedor: use como fato principal.' || E'\n' ||
      '3) O nome do estabelecimento vale mais que `categoria_do_banco`, que erra com frequência.' || E'\n' ||
      '4) IFD ou IFOOD é entrega de comida (Delivery), exceto quando o nome for de farmácia, mercado, padaria ou pet shop. DL ou UBER é aplicativo de transporte.' || E'\n' ||
      '5) Contas do grupo de bens são para compras duráveis de valor alto; objeto comum de casa é despesa.' || E'\n' ||
      '6) Os exemplos entre parênteses em cada conta foram conferidos pelo dono das contas.'))));
END $$;

-- ---------------------------------------------------------------------------
-- Fila: 'jev' = ainda não perguntado; 'jev_web' = JEV em dúvida, falta pesquisar
-- ---------------------------------------------------------------------------
CREATE FUNCTION financas.ia_fila(p_familia uuid, p_etapa text DEFAULT 'jev', p_limite int DEFAULT 50, p_teste boolean DEFAULT false)
RETURNS TABLE (lancamento_id uuid, chave text, consulta text, pessoa boolean, pesquisar boolean)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH base AS (
    SELECT l.id, l.data_competencia, financas.chave_fornecedor(l.descricao) AS chave, l.descricao,
           financas._ia_protegido(l.familia_id, l.descricao, t.dados) AS pessoa,
           financas._ia_texto(concat_ws(' ', nullif(t.dados->'merchant'->>'merchant_name',''), l.descricao)) AS consulta
      FROM financas.lancamentos l
      JOIN financas.partidas p ON p.id = financas.partida_categoria(l.id)
      JOIN financas.contas c ON c.id = p.conta_id
      LEFT JOIN LATERAL (SELECT x.dados FROM financas.transacoes_externas x WHERE x.lancamento_id = l.id LIMIT 1) t ON true
     WHERE l.familia_id = p_familia AND NOT l.estornado AND l.tipo IN ('normal','compra_cartao')
       AND l.revisado = p_teste AND l.origem_externa IS NOT NULL
       AND c.subtipo IN ('resultado','bens')
       AND (NOT p_teste OR c.codigo NOT IN ('5.12.1.01','5.12.1.03'))
  ), b AS (
    SELECT * FROM base
     WHERE NOT (pessoa AND descricao ~* '^(pix|transfer|pagamento de pix|recebimento)')
       AND NOT (pessoa AND p_teste)
  ), u AS (  -- no teste, um lançamento por fornecedor
    SELECT b.*, row_number() OVER (PARTITION BY CASE WHEN p_teste THEN b.chave ELSE b.id::text END ORDER BY b.data_competencia DESC, b.id) AS rn FROM b
  )
  SELECT u.id, u.chave, u.consulta, u.pessoa,
         NOT EXISTS (SELECT 1 FROM financas.fornecedores_info f WHERE f.familia_id = p_familia AND f.chave = u.chave
                      AND f.pesquisado_em > now() - interval '180 days')
    FROM u
   WHERE u.rn = 1
     AND NOT EXISTS (SELECT 1 FROM financas.classificacoes_ia i WHERE i.lancamento_id = u.id AND i.teste = p_teste
                      AND i.etapa = p_etapa AND i.acao <> 'erro')
     AND (SELECT count(*) FROM financas.classificacoes_ia i WHERE i.lancamento_id = u.id AND i.teste = p_teste
           AND i.etapa = p_etapa AND i.acao = 'erro') < 3
     AND CASE p_etapa WHEN 'jev' THEN true
           ELSE NOT u.pessoa AND EXISTS (SELECT 1 FROM financas.classificacoes_ia i WHERE i.lancamento_id = u.id AND i.teste = p_teste
                         AND i.etapa = 'jev' AND (i.acao = 'pesquisar' OR (i.teste AND i.probabilidade < 0.9))) END
   ORDER BY u.data_competencia, u.id LIMIT p_limite;
$$;

CREATE FUNCTION financas.ia_guardar_fornecedor(p_familia uuid, p_chave text, p_resumo text, p_fonte text, p_encontrado boolean)
RETURNS void LANGUAGE sql SET search_path = '' AS $$
  INSERT INTO financas.fornecedores_info (familia_id, chave, encontrado, resumo, fonte)
  VALUES (p_familia, p_chave, coalesce(p_encontrado,false), left(p_resumo,600), left(p_fonte,300))
  ON CONFLICT (familia_id, chave) DO UPDATE
     SET encontrado = excluded.encontrado, resumo = excluded.resumo, fonte = excluded.fonte, pesquisado_em = now();
$$;

-- ---------------------------------------------------------------------------
-- Resposta do JEV: registra e, fora do teste, classifica.
-- Nunca mexe no que já foi revisado por uma pessoa.
-- ---------------------------------------------------------------------------
CREATE FUNCTION financas.ia_registrar(p_lancamento uuid, p_etapa text, p_resposta jsonb, p_erro text DEFAULT NULL, p_teste boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE l financas.lancamentos; v_partida uuid; v_opcao text; v_prob numeric; v_conta financas.contas; v_alt jsonb;
        v_limiar numeric; v_acao text; v_ant financas.classificacoes_ia; v_motivo text; v_info text; v_erro text := nullif(p_erro,'');
        v_aplicar boolean := true;
BEGIN
  SELECT * INTO l FROM financas.lancamentos WHERE id = p_lancamento FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Lançamento não encontrado'; END IF;
  v_opcao := p_resposta->'answers'->'conta'->>'choice';
  IF v_opcao IS NOT NULL THEN
    v_prob := round((p_resposta->'answers'->'conta'->'probabilities'->>v_opcao)::numeric, 3);
    SELECT * INTO v_conta FROM financas.contas
     WHERE familia_id = l.familia_id AND analitica AND codigo = replace(substr(v_opcao,2),'_','.');
  END IF;
  IF v_erro IS NULL AND (v_conta.id IS NULL OR v_prob IS NULL) THEN v_erro := 'Resposta do JEV sem conta válida'; END IF;
  IF v_erro IS NOT NULL THEN
    INSERT INTO financas.classificacoes_ia (familia_id, lancamento_id, teste, etapa, acao, erro)
    VALUES (l.familia_id, l.id, p_teste, p_etapa, 'erro', left(v_erro,800));
    RETURN jsonb_build_object('acao','erro','erro',v_erro);
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object('conta_id',c.id,'codigo',c.codigo,'nome',c.nome,'probabilidade',x.pr) ORDER BY x.pr DESC),'[]')
    INTO v_alt
    FROM (SELECT key, value::numeric AS pr FROM jsonb_each_text(p_resposta->'answers'->'conta'->'probabilities')
           WHERE key <> v_opcao AND value::numeric >= 0.03 ORDER BY value::numeric DESC LIMIT 3) x
    JOIN financas.contas c ON c.familia_id = l.familia_id AND c.codigo = replace(substr(x.key,2),'_','.');

  IF p_etapa = 'jev_web' THEN
    SELECT f.resumo INTO v_info FROM financas.fornecedores_info f
     WHERE f.familia_id = l.familia_id AND f.chave = financas.chave_fornecedor(l.descricao) AND f.encontrado;
  END IF;
  v_motivo := 'JEV: ' || round(v_prob*100) || '% de certeza em ' || v_conta.nome || coalesce('. Pesquisa: ' || v_info, '');

  SELECT ia_limiar INTO v_limiar FROM financas.config_familia WHERE familia_id = l.familia_id;
  IF p_teste THEN v_acao := 'teste';
  ELSIF l.revisado OR l.estornado THEN v_acao := 'ignorado';
  ELSIF v_limiar IS NOT NULL AND v_prob >= v_limiar AND v_conta.codigo <> '5.12.1.03' THEN v_acao := 'automatico';
  ELSIF p_etapa = 'jev' AND v_prob < coalesce(v_limiar, 0.9) THEN v_acao := 'pesquisar';
  ELSE v_acao := 'revisar';
  END IF;

  IF v_acao IN ('automatico','revisar','pesquisar') THEN
    -- a segunda resposta só substitui a primeira se vier com mais certeza
    IF p_etapa = 'jev_web' AND v_acao = 'revisar' THEN
      SELECT * INTO v_ant FROM financas.classificacoes_ia
       WHERE lancamento_id = l.id AND NOT teste AND etapa = 'jev' AND acao <> 'erro' ORDER BY created_at DESC LIMIT 1;
      v_aplicar := v_ant.id IS NULL OR v_prob >= v_ant.probabilidade;
    END IF;
    IF v_aplicar THEN
      v_partida := financas.partida_categoria(l.id);
      BEGIN
        PERFORM financas.reclassificar(ARRAY[v_partida], v_conta.id, v_motivo, 'ia');
        PERFORM set_config('financas.rpc', 'on', true);
        UPDATE financas.lancamentos SET revisado = (v_acao = 'automatico') WHERE id = l.id;
      EXCEPTION WHEN OTHERS THEN
        v_erro := SQLERRM; v_acao := 'revisar';   -- mantém a conta atual, para revisão
      END;
    END IF;
  END IF;

  INSERT INTO financas.classificacoes_ia (familia_id, lancamento_id, teste, etapa, acao, conta_id, probabilidade, alternativas, motivo, modelo, erro)
  VALUES (l.familia_id, l.id, p_teste, p_etapa, v_acao, v_conta.id, v_prob, v_alt, v_motivo, p_resposta->>'model', v_erro);
  RETURN jsonb_build_object('acao', v_acao, 'conta', v_conta.codigo, 'probabilidade', v_prob);
END $$;

-- Pendentes que uma regra nova ou o histórico firme já resolvem (sem IA)
CREATE FUNCTION financas.reavaliar_pendentes(p_familia uuid)
RETURNS int LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE r record; s record; v_conta uuid; v_n int := 0;
BEGIN
  FOR r IN SELECT l.id, l.descricao, p.id AS partida_id, p.conta_id, p.credito - p.debito AS valor,
                  (SELECT p2.conta_id FROM financas.partidas p2 JOIN financas.contas c2 ON c2.id = p2.conta_id
                    WHERE p2.lancamento_id = l.id AND c2.subtipo IN ('disponivel','cartao') LIMIT 1) AS conta_fin
             FROM financas.lancamentos l JOIN financas.partidas p ON p.id = financas.partida_categoria(l.id)
            WHERE l.familia_id = p_familia AND NOT l.revisado AND NOT l.estornado AND l.tipo IN ('normal','compra_cartao')
  LOOP
    SELECT * INTO s FROM financas.sugerir_conta(p_familia, r.descricao, r.valor, r.conta_fin) LIMIT 1;
    v_conta := CASE WHEN s.origem = 'regra' OR s.conta_id = financas.historico_firme(p_familia, r.descricao) THEN s.conta_id END;
    CONTINUE WHEN v_conta IS NULL;
    BEGIN
      IF v_conta <> r.conta_id THEN
        PERFORM financas.reclassificar(ARRAY[r.partida_id], v_conta, 'regra ou histórico do fornecedor', 'historico');
      END IF;
      PERFORM set_config('financas.rpc', 'on', true);
      UPDATE financas.lancamentos SET revisado = true WHERE id = r.id;
      v_n := v_n + 1;
    EXCEPTION WHEN OTHERS THEN NULL;   -- troca não permitida: continua para revisão
    END;
  END LOOP;
  RETURN v_n;
END $$;

-- ---------------------------------------------------------------------------
-- Leitura pelo app e calibração
-- ---------------------------------------------------------------------------
CREATE VIEW financas.v_ia_sugestoes WITH (security_invoker = true) AS
SELECT DISTINCT ON (i.lancamento_id) i.familia_id, i.lancamento_id, i.etapa, i.acao, i.conta_id, c.codigo, c.nome AS conta_nome,
       i.probabilidade, i.alternativas, i.motivo, i.created_at
  FROM financas.classificacoes_ia i JOIN financas.contas c ON c.id = i.conta_id
 WHERE NOT i.teste AND i.acao <> 'ignorado'
 ORDER BY i.lancamento_id, i.probabilidade DESC, i.created_at DESC;

-- Acerto = conta sugerida é a que ficou depois da revisão. 'automatico' não conta como conferido.
CREATE VIEW financas.v_ia_calibracao WITH (security_invoker = true) AS
SELECT i.familia_id, i.teste, i.etapa,
       CASE WHEN i.probabilidade >= 0.95 THEN '0.95-1.00' WHEN i.probabilidade >= 0.90 THEN '0.90-0.95'
            WHEN i.probabilidade >= 0.80 THEN '0.80-0.90' WHEN i.probabilidade >= 0.60 THEN '0.60-0.80' ELSE 'abaixo de 0.60' END AS faixa,
       count(*) AS total,
       count(*) FILTER (WHERE l.revisado AND i.acao <> 'automatico') AS conferidos,
       count(*) FILTER (WHERE l.revisado AND i.acao <> 'automatico' AND p.conta_id = i.conta_id) AS acertos
  FROM financas.classificacoes_ia i
  JOIN financas.lancamentos l ON l.id = i.lancamento_id
  JOIN financas.partidas p ON p.id = financas.partida_categoria(l.id)
 WHERE i.conta_id IS NOT NULL AND NOT l.estornado AND i.acao <> 'ignorado'
 GROUP BY 1,2,3,4;
GRANT SELECT ON financas.v_ia_sugestoes, financas.v_ia_calibracao TO authenticated, service_role;

-- Só o fluxo automático (service_role / dono) executa
REVOKE EXECUTE ON FUNCTION financas.ia_montar(uuid,boolean,boolean), financas.ia_fila(uuid,text,int,boolean),
  financas.ia_registrar(uuid,text,jsonb,text,boolean), financas.ia_guardar_fornecedor(uuid,text,text,text,boolean),
  financas.reavaliar_pendentes(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION financas.ia_montar(uuid,boolean,boolean), financas.ia_fila(uuid,text,int,boolean),
  financas.ia_registrar(uuid,text,jsonb,text,boolean), financas.ia_guardar_fornecedor(uuid,text,text,text,boolean),
  financas.reavaliar_pendentes(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION financas.chave_fornecedor(text), financas.mesmo_fornecedor(text,text),
  financas.historico_firme(uuid,text), financas._ia_sem_conferencia(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION financas._ia_pessoa(text,jsonb), financas._ia_protegido(uuid,text,jsonb), financas._ia_texto(text) TO service_role;
REVOKE EXECUTE ON FUNCTION financas.chave_fornecedor(text), financas.mesmo_fornecedor(text,text),
  financas.historico_firme(uuid,text), financas._ia_pessoa(text,jsonb), financas._ia_protegido(uuid,text,jsonb),
  financas._ia_texto(text), financas._ia_sem_conferencia(uuid) FROM PUBLIC, anon;
