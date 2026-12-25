-- Regressão dos achados do avaliador cego (P1–P7) + portão de escrita (0008)
\set QUIET on
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
SET financas.hoje = '2026-12-31';
SELECT financas.criar_familia('Endurecimento') AS fam \gset
SELECT id AS cc   FROM financas.contas WHERE familia_id=:'fam' AND codigo='1.1.1.01' \gset
SELECT id AS merc FROM financas.contas WHERE familia_id=:'fam' AND codigo='5.02.1.01' \gset
SELECT id AS rest FROM financas.contas WHERE familia_id=:'fam' AND codigo='5.02.2.01' \gset
SELECT id AS pl0  FROM financas.contas WHERE familia_id=:'fam' AND codigo='3.1.1.01' \gset
SELECT id AS sal  FROM financas.contas WHERE familia_id=:'fam' AND codigo='4.01.1.01' \gset
SELECT id AS eletr FROM financas.contas WHERE familia_id=:'fam' AND codigo='1.2.2.03' \gset
SELECT financas.lancar_rapido(:'fam', 100, :'merc', :'cc', 'Mercado P', '2026-12-10') AS l1 \gset
SELECT id AS pm FROM financas.partidas WHERE lancamento_id=:'l1' AND conta_id=:'merc' \gset
SELECT financas.lancar_rapido(:'fam', 80, :'merc', :'cc', 'Merc2', '2026-12-11') AS l2 \gset
SELECT financas.estornar(:'l2', 'dup') \g /dev/null
SELECT id AS pm2 FROM financas.partidas WHERE lancamento_id=:'l2' AND conta_id=:'merc' \gset
SELECT financas.criar_cartao(:'fam','K',20,28,1000,:'cc') AS k \gset
SELECT financas.compra_cartao(:'k','2026-12-15','TV',600,:'merc',3) AS c3 \gset

CREATE TEMP TABLE _r (caso text, bloqueado boolean, msg text);
GRANT ALL ON _r TO PUBLIC;
CREATE FUNCTION pg_temp.tenta(caso text, sql text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_msg text;
BEGIN
  BEGIN
    EXECUTE sql;
    SET CONSTRAINTS ALL IMMEDIATE;   -- dispara os triggers deferidos aqui dentro
    RAISE EXCEPTION 'rollback_teste'; -- desfaz o efeito: cada caso parte do mesmo estado
  EXCEPTION WHEN OTHERS THEN v_msg := SQLERRM;
  END;
  INSERT INTO _r VALUES (caso, v_msg <> 'rollback_teste', CASE WHEN v_msg = 'rollback_teste' THEN 'aceito' ELSE v_msg END);
END $$;

\o /dev/null
SELECT pg_temp.tenta('P1 partidas em lançamento antigo (direto)', format(
  $q$INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito) VALUES
   (%L,%L,%L,5000,0),(%L,%L,%L,0,5000)$q$, :'l1', :'fam', :'rest', :'l1', :'fam', :'sal'));
SELECT pg_temp.tenta('P1b idem, mesmo com o portão aberto', format(
  $q$SELECT set_config('financas.rpc','on',true); INSERT INTO financas.partidas (lancamento_id, familia_id, conta_id, debito, credito) VALUES
   (%L,%L,%L,5000,0),(%L,%L,%L,0,5000)$q$, :'l1', :'fam', :'rest', :'l1', :'fam', :'sal'));
SELECT pg_temp.tenta('P2 reclassificar despesa → PL', format($q$SELECT financas.reclassificar(ARRAY[%L]::uuid[], %L, 'x')$q$, :'pm', :'pl0')) \g /dev/null
SELECT pg_temp.tenta('P2b reclassificar despesa → receita', format($q$SELECT financas.reclassificar(ARRAY[%L]::uuid[], %L, 'x')$q$, :'pm', :'sal')) \g /dev/null
SELECT pg_temp.tenta('P3 reclassificar lançamento estornado', format($q$SELECT financas.reclassificar(ARRAY[%L]::uuid[], %L, 'y')$q$, :'pm2', :'rest')) \g /dev/null
SELECT pg_temp.tenta('P4 UPDATE estornado direto', format($q$UPDATE financas.lancamentos SET estornado = true WHERE id = %L$q$, :'l1')) \g /dev/null
SELECT pg_temp.tenta('P5 UPDATE datas da fatura', format($q$UPDATE financas.faturas SET data_vencimento='2027-03-28' WHERE cartao_id=%L$q$, :'k')) \g /dev/null
SELECT pg_temp.tenta('P5b UPDATE datas da fatura com portão aberto', format(
  $q$SELECT set_config('financas.rpc','on',true); UPDATE financas.faturas SET data_vencimento='2027-03-28' WHERE cartao_id=%L$q$, :'k'));
SELECT pg_temp.tenta('G1 INSERT direto em lancamentos', format(
  $q$INSERT INTO financas.lancamentos (familia_id, data_competencia, descricao) VALUES (%L,'2026-12-01','x')$q$, :'fam'));
SELECT pg_temp.tenta('G2 UPDATE direto em parcelas', format($q$UPDATE financas.parcelas SET valor = valor WHERE lancamento_id=%L$q$, :'c3')) \g /dev/null
SELECT pg_temp.tenta('G3 DELETE direto em parcelas', format($q$DELETE FROM financas.parcelas WHERE lancamento_id=%L$q$, :'c3')) \g /dev/null
-- controles positivos: o caminho legítimo continua funcionando
SELECT pg_temp.tenta('OK reclassificar despesa → despesa', format($q$SELECT financas.reclassificar(ARRAY[%L]::uuid[], %L, 'ok')$q$, :'pm', :'rest')) \g /dev/null
SELECT pg_temp.tenta('OK reclassificar despesa → bens', format($q$SELECT financas.reclassificar(ARRAY[%L]::uuid[], %L, 'ok')$q$, :'pm', :'eletr')) \g /dev/null

\o
\echo '── Resultado das tentativas'
SELECT caso, CASE WHEN bloqueado THEN 'bloqueado' ELSE 'aceito' END AS resultado, left(msg, 90) AS mensagem FROM _r;

\echo '── P6: estorno de compra 600 em 3x em 16/12 → previsto de 2027 deve zerar'
SELECT financas.estornar(:'c3','devolução','2026-12-16') \g /dev/null
SELECT to_char(referencia,'MM/YY') ref, itens, encargos, saldo_aberto, situacao FROM financas.v_faturas WHERE cartao_id=:'k' ORDER BY referencia;
SELECT coalesce(round(-sum(valor),2),0) AS prev_saidas FROM financas.fluxo_caixa_detalhe(:'fam','2027-01-01','2027-12-31') WHERE natureza = 'previsto' \gset
SELECT coalesce(sum(saldo_aberto),0) AS aberto FROM financas.v_faturas WHERE cartao_id=:'k' \gset

\echo '── P7: usuário comum chamando a ponte do legado'
SET request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
SELECT financas.criar_familia('intrusa') AS f2 \gset
SELECT pg_temp.tenta('P7 intruso lê carteira legada', format($q$SELECT * FROM financas.importar_carteira_legado(%L, true)$q$, :'f2')) \g /dev/null
SELECT caso, msg FROM _r WHERE caso LIKE 'P7%';

CREATE TEMP TABLE _p AS SELECT :prev_saidas::numeric prev, :aberto::numeric aberto;
DO $$ DECLARE v record; p _p;
BEGIN
  SELECT * INTO p FROM _p;
  FOR v IN SELECT * FROM _r LOOP
    IF v.caso LIKE 'OK%' THEN ASSERT NOT v.bloqueado, v.caso || ': ' || v.msg;
    ELSE ASSERT v.bloqueado, v.caso || ' deveria ser bloqueado'; END IF;
  END LOOP;
  ASSERT (SELECT count(*) FROM _r) = 14, 'casos executados';
  ASSERT p.prev = 0 AND p.aberto = 0, format('após estorno: previsto %s, em aberto %s', p.prev, p.aberto);
  RAISE NOTICE '✔ P1–P5, P7 e portão: 12 escritas indevidas bloqueadas (P7 incluído); 2 reclassificações legítimas aceitas';
  RAISE NOTICE '✔ P6: estorno de parcelado zera faturas futuras e o previsto de 2027';
END $$;
RESET ROLE;
