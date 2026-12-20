-- =============================================================================
-- Finanças Julio — 0008 · Endurecimento (achados do avaliador cego, iteração 2)
--
-- 1. Portão de escrita: usuários do app (roles authenticated/anon) só gravam em
--    lancamentos, partidas, parcelas, faturas e posicoes através das RPCs.
--    Cada RPC de escrita liga a GUC local `financas.rpc` (set_config(..., true),
--    válida só na transação). O PostgREST não expõe set_config, então o cliente
--    não consegue ligá-la. Administração (postgres/service_role) não é bloqueada.
-- 2. Partidas só entram na MESMA transação em que o lançamento foi criado
--    (lancamentos.created_at é forçado para now(), o instante da transação).
-- 3. Faturas: datas, referência e cartão são imutáveis; só observação muda.
-- 4. Regras: padrão limitado a 200 caracteres (mitiga regex patológica).
-- =============================================================================

CREATE OR REPLACE FUNCTION financas.exigir_rpc() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF current_user IN ('authenticated', 'anon')
     AND coalesce(current_setting('financas.rpc', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Escrita direta em financas.% não é permitida: use a função do app', TG_TABLE_NAME
      USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;

CREATE TRIGGER a00_rpc BEFORE INSERT OR UPDATE ON financas.lancamentos FOR EACH ROW EXECUTE FUNCTION financas.exigir_rpc();
CREATE TRIGGER a00_rpc BEFORE INSERT ON financas.partidas FOR EACH ROW EXECUTE FUNCTION financas.exigir_rpc();
CREATE TRIGGER a00_rpc BEFORE INSERT OR UPDATE OR DELETE ON financas.parcelas FOR EACH ROW EXECUTE FUNCTION financas.exigir_rpc();
CREATE TRIGGER a00_rpc BEFORE INSERT OR UPDATE OR DELETE ON financas.faturas FOR EACH ROW EXECUTE FUNCTION financas.exigir_rpc();
CREATE TRIGGER a00_rpc BEFORE INSERT OR UPDATE OR DELETE ON financas.posicoes FOR EACH ROW EXECUTE FUNCTION financas.exigir_rpc();

-- 2. Partida só na transação do lançamento
CREATE OR REPLACE FUNCTION financas.tg_lancamentos_carimbo() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN NEW.created_at := now(); RETURN NEW; END $$;
CREATE TRIGGER a01_carimbo BEFORE INSERT ON financas.lancamentos FOR EACH ROW EXECUTE FUNCTION financas.tg_lancamentos_carimbo();

CREATE OR REPLACE FUNCTION financas.tg_partidas_mesma_transacao() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF (SELECT created_at FROM financas.lancamentos WHERE id = NEW.lancamento_id) IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'Partidas só podem ser incluídas na transação que criou o lançamento (use estorno + novo lançamento)';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER a01_mesma_transacao BEFORE INSERT ON financas.partidas FOR EACH ROW EXECUTE FUNCTION financas.tg_partidas_mesma_transacao();

-- 3. Faturas: só observação é editável
CREATE OR REPLACE FUNCTION financas.tg_faturas_imutavel() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF EXISTS (SELECT 1 FROM financas.parcelas WHERE fatura_id = OLD.id)
       OR EXISTS (SELECT 1 FROM financas.lancamentos WHERE fatura_id = OLD.id) THEN
      RAISE EXCEPTION 'Fatura com movimento não pode ser excluída';
    END IF;
    RETURN OLD;
  END IF;
  IF (NEW.cartao_id, NEW.familia_id, NEW.referencia, NEW.data_fechamento, NEW.data_vencimento)
     IS DISTINCT FROM (OLD.cartao_id, OLD.familia_id, OLD.referencia, OLD.data_fechamento, OLD.data_vencimento) THEN
    RAISE EXCEPTION 'Datas, referência e cartão da fatura são imutáveis';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER a02_imutavel BEFORE UPDATE OR DELETE ON financas.faturas FOR EACH ROW EXECUTE FUNCTION financas.tg_faturas_imutavel();

-- 4. Regras
ALTER TABLE financas.regras ADD CONSTRAINT regras_padrao_tamanho CHECK (char_length(padrao) <= 200);
