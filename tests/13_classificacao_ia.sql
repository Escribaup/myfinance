-- =============================================================================
-- Suíte 13 — Classificação automática (0015). Nomes e valores fictícios.
-- =============================================================================
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
SET financas.hoje = '2026-12-20';
SELECT financas.criar_familia('Família teste IA') AS fam \gset
SELECT financas.configurar_familia(:'fam', '2026-11-01', ARRAY['111.222.333-44']);
SELECT financas.criar_conta(:'fam', '1.1.1', 'Banco — conta', 'disponivel') AS cc \gset
RESET ROLE;
SELECT financas.vincular_conta_externa(:'fam', 'belvo', 'IA-CC', :'cc', NULL);
RESET request.jwt.claim.sub;   -- como no n8n: sem usuário logado
SELECT set_config('t.fam', :'fam', false), set_config('t.cc', :'cc', false);

DO $$
DECLARE f uuid := current_setting('t.fam'); cc uuid := current_setting('t.cc'); merc uuid := financas.conta_codigo(f,'5.02.1.01');
        nc uuid := financas.conta_codigo(f,'5.12.1.01'); rep uuid := financas.conta_codigo(f,'5.01.1.04'); rest uuid := financas.conta_codigo(f,'5.02.2.01');
        ids uuid[] := '{}'; a uuid; b uuid; c uuid; d uuid; r record; j jsonb; q jsonb; n int; antes numeric; i int;
BEGIN
  -- identidade
  ASSERT financas.mesmo_fornecedor(financas.chave_fornecedor('MAT CONSTRUCAO XYZ   CURITIBA     BR (2x)'), financas.chave_fornecedor('MAT CONSTRUCAO XYZ'));
  ASSERT financas.mesmo_fornecedor(financas.chave_fornecedor('DOCES DA PRACA CENTRACURITIBABRA'), financas.chave_fornecedor('DOCES DA PRACA C'));
  ASSERT financas.chave_fornecedor('DL     *UBER*RIDES') = financas.chave_fornecedor('DL*UberRides');
  ASSERT financas.chave_fornecedor('DL') <> financas.chave_fornecedor('DL*UberRides');
  ASSERT financas.chave_fornecedor('Pix enviado LOJA ABC') = financas.chave_fornecedor('Transferência enviada pelo Pix|Loja ABC');
  ASSERT financas.chave_fornecedor('Pix enviado LOJA ABC') <> financas.chave_fornecedor('Pix recebido LOJA ABC');
  ASSERT NOT financas.mesmo_fornecedor(financas.chave_fornecedor('AMAZONMKTPLC*LOJA UM'), financas.chave_fornecedor('AMAZONMKTPLC'));
  ASSERT NOT financas.mesmo_fornecedor('',''), 'vazio não casa';

  -- privacidade
  ASSERT financas._ia_pessoa('Pix enviado FULANA DE TAL','{}');
  ASSERT financas._ia_pessoa('99999999BeatrizCURITIBABRA','{}');
  ASSERT financas._ia_pessoa('RICARDO TESTE SILVA','{}');
  ASSERT financas._ia_pessoa('Pix enviado MERCADO X LTDA','{"counterparty":{"type":"INDIVIDUAL"}}');
  ASSERT NOT financas._ia_pessoa('Pix enviado MERCADO X LTDA','{}');
  ASSERT NOT financas._ia_pessoa('ANA PADARIA E CONFEITARIA','{}');
  ASSERT NOT financas._ia_pessoa('SANTA FELICIDADE','{}');
  ASSERT financas._ia_pessoa('Pix recebido FULANA - SOCIEDADE INDIVIDUAL DE ADVOCACIA','{}');
  ASSERT financas._ia_protegido(f,'LOJA X','{"merchant":{"merchant_name":"Beatriz Teste"}}');
  ASSERT NOT financas._ia_protegido(f,'XISTO YPSILONCURITIBABRA','{}');
  UPDATE financas.config_familia SET ia_bloqueados = ARRAY['Xisto Ypsilon'] WHERE familia_id = f;
  ASSERT financas._ia_protegido(f,'XISTO YPSILONCURITIBABRA','{}'), 'lista de nomes bloqueados';
  ASSERT financas._ia_texto('LOJA 123.456.789-00 (3x)') = 'LOJA';

  -- 2 usos: fica para revisão; 3 usos: firme
  FOR i IN 1..3 LOOP
    a := financas.registrar(jsonb_build_object('familia_id',f,'data_competencia','2026-11-0'||i,'data_pagamento','2026-11-0'||i,'descricao','MERCADO BOM PRECO',
      'partidas', jsonb_build_array(jsonb_build_object('conta_id',merc,'debito',10*i), jsonb_build_object('conta_id',cc,'credito',10*i))));
    IF i = 2 THEN
      SELECT * INTO r FROM financas._of_categorizar(f,'MERCADO BOM PRECO CURITIBABRA',-5,cc,NULL,NULL,false);
      ASSERT r.conta_id = merc AND NOT r.revisado, '2 usos não bastam';
    END IF;
  END LOOP;
  SELECT * INTO r FROM financas._of_categorizar(f,'MERCADO BOM PRECO CURITIBABRA',-5,cc,NULL,NULL,false);
  ASSERT r.conta_id = merc AND r.revisado, '3 usos na mesma conta entram direto';

  -- lançamentos importados
  PERFORM financas._stage_belvo(f,'IA-CC','[
   {"transaction_id":"A","amount":50,"type":"OUTFLOW","description":"QWERTY COMERCIO","date":"2026-12-10","status":"PROCESSED"},
   {"transaction_id":"B","amount":60,"type":"OUTFLOW","description":"Pix enviado FULANA DE TAL","date":"2026-12-11","status":"PROCESSED"},
   {"transaction_id":"C","amount":70,"type":"OUTFLOW","description":"ZXCV COMERCIO","date":"2026-12-12","status":"PROCESSED"},
   {"transaction_id":"D","amount":80,"type":"OUTFLOW","description":"MARIA TESTE SOUZA","date":"2026-12-13","status":"PROCESSED"}]');
  PERFORM financas.sincronizar_open_finance(f,'belvo','IA-CC',1000,'[]'::jsonb,'2026-12-20');
  SELECT lancamento_id INTO a FROM financas.transacoes_externas WHERE familia_id=f AND transacao_id='A';
  SELECT lancamento_id INTO b FROM financas.transacoes_externas WHERE familia_id=f AND transacao_id='B';
  SELECT lancamento_id INTO c FROM financas.transacoes_externas WHERE familia_id=f AND transacao_id='C';
  SELECT lancamento_id INTO d FROM financas.transacoes_externas WHERE familia_id=f AND transacao_id='D';
  SELECT sum(debito-credito) INTO antes FROM financas.partidas WHERE conta_id = cc;

  ASSERT (SELECT count(*) FROM financas.ia_fila(f)) = 3, 'Pix para pessoa fica fora da fila';
  ASSERT NOT EXISTS (SELECT 1 FROM financas.ia_fila(f) WHERE lancamento_id = b);
  q := financas.ia_montar(d);
  ASSERT q::text !~* 'MARIA|SOUZA' OR (q->'corpo')::text !~* 'MARIA|SOUZA', 'nome não pode sair';
  ASSERT (q->'corpo')::text !~* 'MARIA|SOUZA', 'nome não pode sair no corpo';
  q := financas.ia_montar(a);
  ASSERT q->'corpo'->'questions'->'conta'->'criteria'->>'c5_02_1_01' LIKE '%MERCADO BOM PRECO%', 'exemplos do histórico';
  ASSERT NOT (q->'corpo'->'questions'->'conta'->'criteria' ? 'c5_12_1_01'), 'não oferece Não classificado';
  ASSERT NOT (q->'corpo'->'questions'->'conta'->'criteria' ? 'c4_01_1_01'), 'gasto não oferece receita';

  -- modo sombra: 97% ainda vai para revisão, na conta sugerida
  j := financas.ia_registrar(a,'jev','{"model":"t","answers":{"conta":{"choice":"c5_02_2_01","probabilities":{"c5_02_2_01":0.97,"c5_02_1_01":0.03}}}}');
  ASSERT j->>'acao' = 'revisar', j::text;
  ASSERT (SELECT NOT l.revisado AND p.conta_id = rest FROM financas.lancamentos l JOIN financas.partidas p ON p.id=financas.partida_categoria(l.id) WHERE l.id=a);
  ASSERT (SELECT count(*) FROM financas.v_ia_sugestoes WHERE lancamento_id=a AND jsonb_array_length(alternativas)=1) = 1;

  -- dúvida → pesquisa; segunda resposta pior não substitui a primeira
  j := financas.ia_registrar(c,'jev','{"answers":{"conta":{"choice":"c5_01_1_04","probabilities":{"c5_01_1_04":0.55}}}}');
  ASSERT j->>'acao' = 'pesquisar', j::text;
  ASSERT (SELECT array_agg(lancamento_id) FROM financas.ia_fila(f,'jev_web')) = ARRAY[c], 'só a dúvida vai para a pesquisa';
  PERFORM financas.ia_guardar_fornecedor(f,(SELECT chave FROM financas.ia_fila(f,'jev_web')),'Loja de ferragens','https://exemplo.com',true);
  ASSERT (SELECT NOT pesquisar FROM financas.ia_fila(f,'jev_web')), 'não pesquisa de novo';
  ASSERT financas.ia_montar(c,true)->'corpo'->'state'->'pesquisa_na_internet'->>'resumo' = 'Loja de ferragens';
  j := financas.ia_registrar(c,'jev_web','{"answers":{"conta":{"choice":"c5_02_2_01","probabilities":{"c5_02_2_01":0.40}}}}');
  ASSERT (SELECT p.conta_id = rep FROM financas.partidas p WHERE p.id=financas.partida_categoria(c)), 'mantém a mais provável';
  ASSERT (SELECT count(*) FROM financas.ia_fila(f,'jev_web')) = 0;

  -- com limiar: entra direto; já revisado: não mexe
  UPDATE financas.config_familia SET ia_limiar = 0.9 WHERE familia_id = f;
  j := financas.ia_registrar(d,'jev','{"answers":{"conta":{"choice":"c5_02_2_01","probabilities":{"c5_02_2_01":0.95}}}}');
  ASSERT j->>'acao' = 'automatico' AND (SELECT revisado FROM financas.lancamentos WHERE id=d), j::text;
  j := financas.ia_registrar(d,'jev_web','{"answers":{"conta":{"choice":"c5_02_1_01","probabilities":{"c5_02_1_01":0.99}}}}');
  ASSERT j->>'acao' = 'ignorado' AND (SELECT p.conta_id = rest FROM financas.partidas p WHERE p.id=financas.partida_categoria(d)), 'revisado é intocável';

  ASSERT financas._ia_sem_conferencia(d), 'automático sem conferência não vira exemplo';
  -- erro e resposta inválida não mudam nada
  j := financas.ia_registrar(a,'jev','{}','timeout'); ASSERT j->>'acao'='erro';
  j := financas.ia_registrar(a,'jev','{"answers":{"conta":{"choice":"c9_9","probabilities":{"c9_9":0.99}}}}'); ASSERT j->>'acao'='erro';

  -- teste: só registra
  j := financas.ia_registrar(d,'jev','{"answers":{"conta":{"choice":"c5_02_1_01","probabilities":{"c5_02_1_01":0.99}}}}',NULL,true);
  ASSERT j->>'acao'='teste' AND (SELECT p.conta_id = rest FROM financas.partidas p WHERE p.id=financas.partida_categoria(d));
  ASSERT (SELECT acertos = 0 AND conferidos = 1 FROM financas.v_ia_calibracao WHERE familia_id=f AND teste), 'calibração conta o erro';

  -- reavaliar: regra nova resolve o Pix da pessoa
  INSERT INTO financas.regras (familia_id,nome,padrao,conta_destino_id) VALUES (f,'t','FULANA DE TAL',financas.conta_codigo(f,'5.01.3.01'));
  n := financas.reavaliar_pendentes(f);
  ASSERT n = 1 AND (SELECT revisado FROM financas.lancamentos WHERE id=b), 'reavaliar: '||n;
  ASSERT antes = (SELECT sum(debito-credito) FROM financas.partidas WHERE conta_id = cc), 'saldo do banco não muda';
END $$;

SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
DO $$ BEGIN
  BEGIN PERFORM financas.ia_fila(current_setting('t.fam')::uuid); RAISE EXCEPTION 'deveria negar'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  ASSERT (SELECT count(*) FROM financas.classificacoes_ia) > 0, 'membro lê';
END $$;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
DO $$ BEGIN ASSERT (SELECT count(*) FROM financas.classificacoes_ia) = 0 AND (SELECT count(*) FROM financas.v_ia_sugestoes) = 0, 'intruso não lê'; END $$;
RESET ROLE;
SELECT 'suíte 13 ok' AS resultado;
