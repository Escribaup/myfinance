-- =============================================================================
-- Finanças Julio — 0004 · Plano de contas pessoal padrão (editável) + cadastros
-- criar_familia() cria a família, o titular (auth.uid()), a árvore de
-- categorias de caixa e o plano de contas de 4 níveis.
-- =============================================================================

CREATE OR REPLACE FUNCTION financas.carregar_plano_padrao(p_familia uuid)
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE r record; v_pai uuid; v_classe financas.classe_conta; v_cat uuid; v_pai_cat uuid;
BEGIN
  -- ---------------- Categorias de caixa (grupo > subgrupo > categoria) ----------
  -- As de resultado espelham o plano (4.x/5.x); as patrimoniais (P.x) são gerenciais.
  CREATE TEMP TABLE _cat (codigo text, nome text, papel text, ordem int) ON COMMIT DROP;
  INSERT INTO _cat VALUES
   ('P.1','Investimentos',NULL,60),('P.1.1','Aplicações e resgates',NULL,1),
     ('P.1.1.01','Investimentos de liquidez',NULL,1),('P.1.1.02','Investimentos de longo prazo',NULL,2),
   ('P.2','Bens e patrimônio',NULL,61),('P.2.1','Aquisição e venda de bens',NULL,1),
     ('P.2.1.01','Imóveis',NULL,1),('P.2.1.02','Veículos',NULL,2),
     ('P.2.1.03','Eletrônicos e equipamentos',NULL,3),('P.2.1.04','Móveis e utensílios',NULL,4),
   ('P.3','Dívidas e cartões',NULL,62),('P.3.1','Cartões de crédito',NULL,1),
     ('P.3.1.01','Cartão — parcelas','cartao_parcelas',1),
     ('P.3.1.02','Cartão — rotativo / saldo anterior','cartao_rotativo',2),
     ('P.3.1.03','Cartão — pagamento não classificado',NULL,3),
     ('P.3.2','Empréstimos e financiamentos',NULL,2),
     ('P.3.2.01','Empréstimos',NULL,1),('P.3.2.02','Financiamentos',NULL,2),
   ('P.4','Movimentações internas',NULL,63),('P.4.1','Transferências e ajustes',NULL,1),
     ('P.4.1.01','Transferências entre contas','transferencia',1),
     ('P.4.1.02','Valores a receber / a pagar',NULL,2),
     ('P.4.1.03','Ajustes de patrimônio',NULL,3);

  -- ---------------- Plano de contas -------------------------------------------
  -- (codigo, nome, subtipo, grupo_balanco, categoria_caixa)
  CREATE TEMP TABLE _pc (codigo text, nome text, subtipo financas.subtipo_conta,
                         gb financas.grupo_balanco, cat text) ON COMMIT DROP;
  INSERT INTO _pc VALUES
  -- ATIVO
  ('1','Ativo','sintetica','AC',NULL),
  ('1.1','Ativo Circulante','sintetica','AC',NULL),
  ('1.1.1','Disponível','sintetica','AC',NULL),
  ('1.1.1.01','Conta corrente principal','disponivel','AC','P.4.1.01'),
  ('1.1.1.02','Carteira (dinheiro)','disponivel','AC','P.4.1.01'),
  ('1.1.1.03','Conta digital','disponivel','AC','P.4.1.01'),
  ('1.1.2','Investimentos de liquidez','sintetica','AC',NULL),
  ('1.1.2.01','Reserva de emergência (liquidez diária)','investimento_liquidez','AC','P.1.1.01'),
  ('1.1.2.02','Tesouro Selic','investimento_liquidez','AC','P.1.1.01'),
  ('1.1.3','Valores a receber','sintetica','AC',NULL),
  ('1.1.3.01','Valores a receber','valores_receber','AC','P.4.1.02'),
  ('1.1.3.02','Reembolsos a receber','valores_receber','AC','P.4.1.02'),
  ('1.2','Ativo Não Circulante','sintetica','ANC',NULL),
  ('1.2.1','Investimentos de longo prazo','sintetica','ANC',NULL),
  ('1.2.1.01','Renda fixa de longo prazo','investimento_lp','ANC','P.1.1.02'),
  ('1.2.1.02','Tesouro IPCA+','investimento_lp','ANC','P.1.1.02'),
  ('1.2.1.03','Ações e FIIs','investimento_lp','ANC','P.1.1.02'),
  ('1.2.1.04','Previdência privada','investimento_lp','ANC','P.1.1.02'),
  ('1.2.2','Bens','sintetica','ANC',NULL),
  ('1.2.2.01','Imóveis','bens','ANC','P.2.1.01'),
  ('1.2.2.02','Veículos','bens','ANC','P.2.1.02'),
  ('1.2.2.03','Eletrônicos e equipamentos','bens','ANC','P.2.1.03'),
  ('1.2.2.04','Móveis e utensílios','bens','ANC','P.2.1.04'),
  -- PASSIVO
  ('2','Passivo','sintetica','PC',NULL),
  ('2.1','Passivo Circulante','sintetica','PC',NULL),
  ('2.1.1','Cartões de crédito','sintetica','PC',NULL),
  ('2.1.2','Empréstimos de curto prazo','sintetica','PC',NULL),
  ('2.1.2.01','Empréstimos de curto prazo','emprestimo','PC','P.3.2.01'),
  ('2.1.3','Contas a pagar','sintetica','PC',NULL),
  ('2.1.3.01','Contas a pagar','contas_pagar','PC','P.4.1.02'),
  ('2.2','Passivo Não Circulante','sintetica','PNC',NULL),
  ('2.2.1','Empréstimos de longo prazo','sintetica','PNC',NULL),
  ('2.2.1.01','Empréstimos de longo prazo','emprestimo','PNC','P.3.2.01'),
  ('2.2.2','Financiamentos','sintetica','PNC',NULL),
  ('2.2.2.01','Financiamento imobiliário','financiamento','PNC','P.3.2.02'),
  ('2.2.2.02','Financiamento de veículo','financiamento','PNC','P.3.2.02'),
  -- PATRIMÔNIO LÍQUIDO
  ('3','Patrimônio Líquido','sintetica','PL',NULL),
  ('3.1','Patrimônio','sintetica','PL',NULL),
  ('3.1.1','Patrimônio próprio','sintetica','PL',NULL),
  ('3.1.1.01','Patrimônio de abertura','patrimonio','PL','P.4.1.03'),
  ('3.1.1.02','Ajustes de avaliação patrimonial','patrimonio','PL','P.4.1.03'),
  ('3.1.1.03','Resultados acumulados','patrimonio','PL','P.4.1.03'),
  -- RECEITAS
  ('4','Receitas','sintetica','RES',NULL),
  ('4.01','Rendimentos do trabalho','sintetica','RES',NULL),
  ('4.01.1','Salários','sintetica','RES',NULL),
  ('4.01.1.01','Salário','resultado','RES',NULL),
  ('4.01.1.02','13º salário e férias','resultado','RES',NULL),
  ('4.01.1.03','Bônus e PLR','resultado','RES',NULL),
  ('4.01.2','Atividade profissional','sintetica','RES',NULL),
  ('4.01.2.01','Pró-labore','resultado','RES',NULL),
  ('4.01.2.02','Honorários e serviços','resultado','RES',NULL),
  ('4.01.2.03','Distribuição de lucros','resultado','RES',NULL),
  ('4.02','Rendimentos financeiros','sintetica','RES',NULL),
  ('4.02.1','Rendimentos','sintetica','RES',NULL),
  ('4.02.1.01','Rendimentos de aplicações','resultado','RES',NULL),
  ('4.02.1.02','Dividendos e JCP','resultado','RES',NULL),
  ('4.02.1.03','Descontos obtidos','resultado','RES',NULL),
  ('4.03','Outras receitas','sintetica','RES',NULL),
  ('4.03.1','Receitas diversas','sintetica','RES',NULL),
  ('4.03.1.01','Aluguéis recebidos','resultado','RES',NULL),
  ('4.03.1.02','Reembolsos','resultado','RES',NULL),
  ('4.03.1.03','Presentes recebidos','resultado','RES',NULL),
  ('4.03.1.04','Restituição de IR','resultado','RES',NULL),
  ('4.03.1.05','Outras receitas','resultado','RES',NULL),
  -- DESPESAS
  ('5','Despesas','sintetica','RES',NULL),
  ('5.01','Moradia','sintetica','RES',NULL),
  ('5.01.1','Habitação','sintetica','RES',NULL),
  ('5.01.1.01','Aluguel','resultado','RES',NULL),
  ('5.01.1.02','Condomínio','resultado','RES',NULL),
  ('5.01.1.03','IPTU','resultado','RES',NULL),
  ('5.01.1.04','Manutenção e reparos','resultado','RES',NULL),
  ('5.01.2','Contas da casa','sintetica','RES',NULL),
  ('5.01.2.01','Energia elétrica','resultado','RES',NULL),
  ('5.01.2.02','Água e esgoto','resultado','RES',NULL),
  ('5.01.2.03','Gás','resultado','RES',NULL),
  ('5.01.2.04','Internet e TV','resultado','RES',NULL),
  ('5.01.2.05','Telefonia celular','resultado','RES',NULL),
  ('5.01.3','Serviços domésticos','sintetica','RES',NULL),
  ('5.01.3.01','Diarista / empregada','resultado','RES',NULL),
  ('5.01.3.02','Outros serviços domésticos','resultado','RES',NULL),
  ('5.02','Alimentação','sintetica','RES',NULL),
  ('5.02.1','Supermercado','sintetica','RES',NULL),
  ('5.02.1.01','Mercado','resultado','RES',NULL),
  ('5.02.1.02','Feira e hortifrúti','resultado','RES',NULL),
  ('5.02.1.03','Padaria e açougue','resultado','RES',NULL),
  ('5.02.2','Refeições fora','sintetica','RES',NULL),
  ('5.02.2.01','Restaurantes','resultado','RES',NULL),
  ('5.02.2.02','Delivery','resultado','RES',NULL),
  ('5.02.2.03','Lanches e cafés','resultado','RES',NULL),
  ('5.03','Transporte','sintetica','RES',NULL),
  ('5.03.1','Veículo próprio','sintetica','RES',NULL),
  ('5.03.1.01','Combustível','resultado','RES',NULL),
  ('5.03.1.02','Manutenção do veículo','resultado','RES',NULL),
  ('5.03.1.03','Seguro do veículo','resultado','RES',NULL),
  ('5.03.1.04','IPVA e licenciamento','resultado','RES',NULL),
  ('5.03.1.05','Estacionamento e pedágio','resultado','RES',NULL),
  ('5.03.2','Mobilidade','sintetica','RES',NULL),
  ('5.03.2.01','Aplicativos de transporte','resultado','RES',NULL),
  ('5.03.2.02','Transporte público','resultado','RES',NULL),
  ('5.04','Saúde','sintetica','RES',NULL),
  ('5.04.1','Planos de saúde','sintetica','RES',NULL),
  ('5.04.1.01','Plano de saúde','resultado','RES',NULL),
  ('5.04.1.02','Plano odontológico','resultado','RES',NULL),
  ('5.04.2','Atendimento','sintetica','RES',NULL),
  ('5.04.2.01','Consultas','resultado','RES',NULL),
  ('5.04.2.02','Exames','resultado','RES',NULL),
  ('5.04.2.03','Terapias','resultado','RES',NULL),
  ('5.04.3','Farmácia','sintetica','RES',NULL),
  ('5.04.3.01','Medicamentos','resultado','RES',NULL),
  ('5.04.4','Bem-estar','sintetica','RES',NULL),
  ('5.04.4.01','Academia e esportes','resultado','RES',NULL),
  ('5.04.4.02','Cuidados pessoais e beleza','resultado','RES',NULL),
  ('5.05','Educação','sintetica','RES',NULL),
  ('5.05.1','Ensino','sintetica','RES',NULL),
  ('5.05.1.01','Escola / faculdade','resultado','RES',NULL),
  ('5.05.1.02','Cursos','resultado','RES',NULL),
  ('5.05.2','Material','sintetica','RES',NULL),
  ('5.05.2.01','Livros e material escolar','resultado','RES',NULL),
  ('5.06','Lazer','sintetica','RES',NULL),
  ('5.06.1','Entretenimento','sintetica','RES',NULL),
  ('5.06.1.01','Cinema, shows e eventos','resultado','RES',NULL),
  ('5.06.1.02','Streaming e assinaturas','resultado','RES',NULL),
  ('5.06.1.03','Hobbies','resultado','RES',NULL),
  ('5.06.2','Viagens','sintetica','RES',NULL),
  ('5.06.2.01','Passagens','resultado','RES',NULL),
  ('5.06.2.02','Hospedagem','resultado','RES',NULL),
  ('5.06.2.03','Passeios e gastos de viagem','resultado','RES',NULL),
  ('5.07','Família','sintetica','RES',NULL),
  ('5.07.1','Filhos','sintetica','RES',NULL),
  ('5.07.1.01','Mesada','resultado','RES',NULL),
  ('5.07.1.02','Atividades extracurriculares','resultado','RES',NULL),
  ('5.07.2','Pets','sintetica','RES',NULL),
  ('5.07.2.01','Ração e acessórios','resultado','RES',NULL),
  ('5.07.2.02','Veterinário','resultado','RES',NULL),
  ('5.07.3','Presentes e doações','sintetica','RES',NULL),
  ('5.07.3.01','Presentes','resultado','RES',NULL),
  ('5.07.3.02','Doações','resultado','RES',NULL),
  ('5.08','Compras pessoais','sintetica','RES',NULL),
  ('5.08.1','Vestuário','sintetica','RES',NULL),
  ('5.08.1.01','Roupas e calçados','resultado','RES',NULL),
  ('5.08.2','Casa e consumo','sintetica','RES',NULL),
  ('5.08.2.01','Utensílios e decoração','resultado','RES',NULL),
  ('5.08.2.02','Pequenos eletrônicos e acessórios','resultado','RES',NULL),
  ('5.09','Impostos e taxas','sintetica','RES',NULL),
  ('5.09.1','Tributos','sintetica','RES',NULL),
  ('5.09.1.01','IRPF (ajuste anual)','resultado','RES',NULL),
  ('5.09.1.02','Carnê-leão','resultado','RES',NULL),
  ('5.09.1.03','IR sobre aplicações','resultado','RES',NULL),
  ('5.09.1.04','Outros tributos','resultado','RES',NULL),
  ('5.09.2','Tarifas','sintetica','RES',NULL),
  ('5.09.2.01','Tarifas bancárias','resultado','RES',NULL),
  ('5.09.2.02','Anuidade de cartão','resultado','RES',NULL),
  ('5.10','Despesas financeiras','sintetica','RES',NULL),
  ('5.10.1','Encargos','sintetica','RES',NULL),
  ('5.10.1.01','Juros do cartão (rotativo)','resultado','RES',NULL),
  ('5.10.1.02','IOF','resultado','RES',NULL),
  ('5.10.1.03','Multas e juros de atraso','resultado','RES',NULL),
  ('5.10.1.04','Juros de empréstimos e financiamentos','resultado','RES',NULL),
  ('5.11','Proteção','sintetica','RES',NULL),
  ('5.11.1','Seguros','sintetica','RES',NULL),
  ('5.11.1.01','Seguro de vida','resultado','RES',NULL),
  ('5.11.1.02','Seguro residencial','resultado','RES',NULL),
  ('5.12','Outras despesas','sintetica','RES',NULL),
  ('5.12.1','Diversas','sintetica','RES',NULL),
  ('5.12.1.01','Não classificado','resultado','RES',NULL),
  ('5.12.1.02','Perdas e baixas de bens','resultado','RES',NULL);

  -- Categorias de resultado espelham 4.x / 5.x (nível 2→1, 3→2, 4→3)
  INSERT INTO _cat
  SELECT codigo, nome, NULL,
         CASE WHEN codigo LIKE '4%' THEN 0 ELSE 10 END + coalesce(nullif(split_part(codigo,'.',2),'')::int, 0)
    FROM _pc WHERE (codigo LIKE '4.%' OR codigo LIKE '5.%');
  UPDATE _cat SET ordem = coalesce(nullif(split_part(codigo,'.',3),'')::int, 0)
   WHERE array_length(string_to_array(codigo,'.'),1) = 3 AND codigo !~ '^P';
  UPDATE _cat SET ordem = coalesce(nullif(split_part(codigo,'.',4),'')::int, 0)
   WHERE array_length(string_to_array(codigo,'.'),1) = 4 AND codigo !~ '^P';

  FOR r IN SELECT *, array_length(string_to_array(codigo,'.'),1) - CASE WHEN codigo ~ '^P' THEN 1 ELSE 1 END AS niv
             FROM _cat ORDER BY array_length(string_to_array(codigo,'.'),1), codigo LOOP
    SELECT id INTO v_pai_cat FROM financas.categorias
     WHERE familia_id = p_familia AND codigo = regexp_replace(r.codigo, '\.[^.]+$', '');
    INSERT INTO financas.categorias (familia_id, pai_id, nivel, codigo, nome, papel, ordem)
    VALUES (p_familia, CASE WHEN r.niv = 1 THEN NULL ELSE v_pai_cat END, r.niv, r.codigo, r.nome, r.papel, r.ordem);
  END LOOP;

  FOR r IN SELECT *, array_length(string_to_array(codigo,'.'),1) AS niv FROM _pc ORDER BY 6, codigo LOOP
    v_classe := (ARRAY['ativo','passivo','pl','receita','despesa'])[left(r.codigo,1)::int]::financas.classe_conta;
    SELECT id INTO v_pai FROM financas.contas
     WHERE familia_id = p_familia AND codigo = regexp_replace(r.codigo, '\.[^.]+$', '') AND r.niv > 1;
    SELECT id INTO v_cat FROM financas.categorias
     WHERE familia_id = p_familia AND codigo = CASE WHEN r.subtipo = 'resultado' THEN r.codigo ELSE r.cat END;
    INSERT INTO financas.contas (familia_id, pai_id, codigo, nome, classe, nivel, analitica, subtipo,
                                 grupo_balanco, natureza, categoria_id, ordem)
    VALUES (p_familia, v_pai, r.codigo, r.nome, v_classe, r.niv, r.subtipo <> 'sintetica', r.subtipo,
            r.gb, CASE WHEN v_classe IN ('ativo','despesa') THEN 'D' ELSE 'C' END, v_cat, 0);
  END LOOP;
END $$;

-- Cria família + titular + plano padrão. SECURITY DEFINER: único ponto de criação.
CREATE OR REPLACE FUNCTION financas.criar_familia(p_nome text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_id uuid; v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Usuário não autenticado'; END IF;
  INSERT INTO financas.familias (nome, criado_por) VALUES (p_nome, v_uid) RETURNING id INTO v_id;
  INSERT INTO financas.membros (familia_id, user_id, papel) VALUES (v_id, v_uid, 'titular');
  PERFORM financas.carregar_plano_padrao(v_id);
  RETURN v_id;
END $$;

-- Convida membro já cadastrado (titular apenas)
CREATE OR REPLACE FUNCTION financas.adicionar_membro(p_familia uuid, p_email text, p_papel financas.papel_membro DEFAULT 'membro')
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user uuid;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM financas.membros WHERE familia_id = p_familia AND user_id = auth.uid() AND papel = 'titular') THEN
    RAISE EXCEPTION 'Apenas o titular pode adicionar membros';
  END IF;
  SELECT id INTO v_user FROM auth.users WHERE lower(email) = lower(p_email);
  IF v_user IS NULL THEN RAISE EXCEPTION 'Não foi possível adicionar este membro. Peça que a pessoa crie a conta e tente de novo.'; END IF;
  INSERT INTO financas.membros (familia_id, user_id, papel) VALUES (p_familia, v_user, p_papel)
  ON CONFLICT (familia_id, user_id) DO UPDATE SET papel = EXCLUDED.papel;
END $$;

-- Nova conta analítica sob um pai (código sequencial automático)
CREATE OR REPLACE FUNCTION financas.criar_conta(p_familia uuid, p_pai_codigo text, p_nome text,
                                                p_subtipo financas.subtipo_conta DEFAULT NULL, p_categoria uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_pai financas.contas; v_cod text; v_id uuid; v_seq int; v_sub financas.subtipo_conta;
BEGIN
  SELECT * INTO v_pai FROM financas.contas WHERE familia_id = p_familia AND codigo = p_pai_codigo;
  IF NOT FOUND THEN RAISE EXCEPTION 'Conta-pai % não encontrada', p_pai_codigo; END IF;
  SELECT coalesce(max(nullif(regexp_replace(codigo, '^.*\.', ''), '')::int), 0) + 1 INTO v_seq
    FROM financas.contas WHERE pai_id = v_pai.id;
  v_cod := p_pai_codigo || '.' || lpad(v_seq::text,
             coalesce((SELECT max(length(regexp_replace(codigo, '^.*\.', ''))) FROM financas.contas WHERE pai_id = v_pai.id),
                      CASE WHEN v_pai.nivel = 3 THEN 2 ELSE 1 END), '0');
  v_sub := coalesce(p_subtipo, CASE WHEN v_pai.nivel = 3 THEN
             (SELECT subtipo FROM financas.contas WHERE pai_id = v_pai.id AND analitica LIMIT 1) END,
             CASE WHEN v_pai.nivel < 3 THEN 'sintetica'::financas.subtipo_conta WHEN v_pai.classe IN ('receita','despesa') THEN 'resultado'::financas.subtipo_conta END);
  IF v_sub IS NULL THEN RAISE EXCEPTION 'Informe o subtipo da conta'; END IF;
  INSERT INTO financas.contas (familia_id, pai_id, codigo, nome, classe, nivel, analitica, subtipo,
                               grupo_balanco, natureza, categoria_id)
  VALUES (p_familia, v_pai.id, v_cod, p_nome, v_pai.classe, v_pai.nivel + 1, v_sub <> 'sintetica', v_sub,
          v_pai.grupo_balanco, v_pai.natureza,
          coalesce(p_categoria, (SELECT categoria_id FROM financas.contas WHERE pai_id = v_pai.id AND categoria_id IS NOT NULL LIMIT 1)))
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

-- Novo cartão: cria a conta de passivo em 2.1.1 e o cadastro
CREATE OR REPLACE FUNCTION financas.criar_cartao(p_familia uuid, p_nome text, p_dia_fechamento int,
       p_dia_vencimento int, p_limite numeric DEFAULT NULL, p_conta_pagamento uuid DEFAULT NULL,
       p_bandeira text DEFAULT NULL, p_final text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_conta uuid; v_id uuid;
BEGIN
  v_conta := financas.criar_conta(p_familia, '2.1.1', 'Cartão ' || p_nome, 'cartao',
              (SELECT id FROM financas.categorias WHERE familia_id = p_familia AND codigo = 'P.3.1.03'));
  INSERT INTO financas.cartoes (familia_id, conta_id, conta_pagamento_id, nome, bandeira, final_cartao,
                                dia_fechamento, dia_vencimento, limite)
  VALUES (p_familia, v_conta, coalesce(p_conta_pagamento, financas.conta_por_subtipo(p_familia, 'disponivel')),
          p_nome, p_bandeira, p_final, p_dia_fechamento, p_dia_vencimento, p_limite)
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA financas TO authenticated;
REVOKE EXECUTE ON FUNCTION financas.carregar_plano_padrao(uuid) FROM authenticated, public;
