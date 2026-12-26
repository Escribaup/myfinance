-- UP: requer financas._hist_carga(n int, j jsonb) preenchida e t.fam definido
SELECT set_config('financas.rpc','on',true);
DO $$
DECLARE f uuid := current_setting('t.fam'); r record; v_l uuid; v_c jsonb; p jsonb; v_cart uuid; v_fat uuid; i int; m jsonb := '{}'; v_disp uuid; v_ini record;
BEGIN
  FOR r IN SELECT * FROM (VALUES ('GANHO','4.03.1','Ganho na venda de bens')) x(k,pai,nome) LOOP
    m := m || jsonb_build_object(r.k, coalesce((SELECT id FROM financas.contas WHERE familia_id=f AND nome=r.nome), financas.criar_conta(f,r.pai,r.nome)));
  END LOOP;
  SELECT m || jsonb_object_agg(codigo,id) INTO m FROM financas.contas WHERE familia_id=f AND analitica;
  m := m || jsonb_build_object('CAIXA',m->'2.2.1.01','CIVIC',m->'2.2.2.02');
  FOR r IN SELECT n, j FROM financas._hist_carga ORDER BY n LOOP
    v_cart := NULL; v_fat := NULL; v_disp := NULL;
    IF r.j->>'k' IS NOT NULL THEN SELECT id INTO STRICT v_cart FROM financas.cartoes WHERE conta_id=(m->>(r.j->>'k'))::uuid; END IF;
    IF r.j->>'f' IS NOT NULL THEN v_fat := financas.fatura_por_referencia(v_cart,((r.j->>'f')||'-01')::date); END IF;
    SELECT c.id INTO v_disp FROM jsonb_array_elements(r.j->'ps') e JOIN financas.contas c ON c.id=(m->>(e->>0))::uuid WHERE c.subtipo='disponivel' LIMIT 1;
    INSERT INTO financas.lancamentos(familia_id,tipo,data_competencia,data_pagamento,descricao,fatura_id,id_externo,conta_origem_id,revisado,origem_externa,observacao)
    VALUES (f,(r.j->>'t')::financas.tipo_lancamento,(r.j->>'d')::date,CASE WHEN v_disp IS NOT NULL THEN (r.j->>'d')::date END,r.j->>'s',v_fat,'h:'||(r.j->>'id'),
            coalesce(v_disp,(m->>(r.j->>'k'))::uuid,(m->>(r.j->'ps'->0->>0))::uuid),(r.j->>'ok')::boolean,CASE WHEN r.j->>'id' LIKE 'k%' OR r.j->'ps' @> '[["1.2.2.05"]]' THEN NULL ELSE 'historico' END,'Histórico jan–out/2026')
    RETURNING id INTO v_l;
    INSERT INTO financas.partidas(lancamento_id,familia_id,conta_id,debito,credito)
    SELECT v_l,f,(m->>(e->>0))::uuid,greatest((e->>1)::numeric,0),greatest(-(e->>1)::numeric,0) FROM jsonb_array_elements(r.j->'ps') e;
    IF r.j->'parc' <> 'null' AND r.j->>'t' IN ('compra_cartao','abertura') THEN
      i := 0;
      FOR p IN SELECT * FROM jsonb_array_elements(r.j->'parc') LOOP
        i := i+1;
        INSERT INTO financas.parcelas(familia_id,lancamento_id,cartao_id,numero,total_parcelas,valor,fatura_id)
        VALUES (f,v_l,v_cart,i,jsonb_array_length(r.j->'parc'),(p->>1)::numeric,financas.fatura_por_referencia(v_cart,((p->>0)||'-01')::date));
      END LOOP;
    END IF;
  END LOOP;
  -- substituição da abertura antiga: inverso exato, conta a conta
  INSERT INTO financas.lancamentos(familia_id,tipo,data_competencia,data_pagamento,descricao,id_externo,conta_origem_id,revisado,origem_externa,observacao)
  VALUES (f,'abertura','2026-11-01','2026-11-01','Substituição da abertura de 01/11/2026 pelo histórico','h:substituicao',(m->>'3.1.1.01')::uuid,true,NULL,'Inverso das aberturas de 01/11/2026') RETURNING id INTO v_l;
  INSERT INTO financas.partidas(lancamento_id,familia_id,conta_id,debito,credito)
  SELECT v_l,f,conta_id,greatest(-s,0),greatest(s,0) FROM (
    SELECT q.conta_id,sum(q.debito-q.credito) s FROM financas.partidas q JOIN financas.lancamentos l ON l.id=q.lancamento_id
     WHERE l.familia_id=f AND coalesce(l.id_externo,'') NOT LIKE 'h:%' AND l.data_competencia<='2026-11-01' AND NOT l.estornado AND l.estorno_de IS NULL
       AND EXISTS (SELECT 1 FROM financas.partidas z WHERE z.lancamento_id=l.id AND z.conta_id=(m->>'3.1.1.01')::uuid)
     GROUP BY 1 HAVING sum(q.debito-q.credito)<>0) z;
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
