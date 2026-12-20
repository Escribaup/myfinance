-- =============================================================================
-- Finanças Julio — 0001 · Núcleo contábil (partidas dobradas)
-- Schema: financas  |  Postgres 15+ (Supabase)
--
-- Princípios:
--   * Todo lançamento tem >= 2 partidas e Σ débitos = Σ créditos (verificado
--     no COMMIT por constraint trigger DEFERRABLE — não só no front).
--   * Lançamentos são imutáveis: correção = estorno (nunca DELETE físico).
--     Única alteração permitida em partida: reclassificação de conta, feita
--     pela função financas.reclassificar(), que grava trilha.
--   * DRE/Balanço usam data_competencia; Fluxo de caixa usa data_pagamento.
--   * Multiusuário por família (household) com RLS em todas as tabelas.
--
-- DOWN: ver 20261220000001_financas_core.down.sql
-- =============================================================================

CREATE SCHEMA IF NOT EXISTS financas;
COMMENT ON SCHEMA financas IS 'Finanças Julio — contabilidade pessoal em partidas dobradas';

-- ---------------------------------------------------------------------------
-- Tipos
-- ---------------------------------------------------------------------------
CREATE TYPE financas.classe_conta AS ENUM ('ativo','passivo','pl','receita','despesa');
CREATE TYPE financas.subtipo_conta AS ENUM (
  'sintetica',              -- nó de agrupamento (não recebe partidas)
  'disponivel',             -- caixa, conta corrente, poupança de movimento
  'investimento_liquidez',  -- AC: CDB liquidez diária, Tesouro Selic, caixinhas
  'valores_receber',        -- AC: adiantamentos, reembolsos, salário a receber
  'investimento_lp',        -- ANC: CDB/LCA longos, IPCA+, ações, FII, previdência
  'bens',                   -- ANC: imóveis, veículos, eletrônicos, móveis
  'cartao',                 -- PC: cartões de crédito
  'contas_pagar',           -- PC: obrigações a pagar (competência ≠ caixa)
  'emprestimo',             -- PC/PNC
  'financiamento',          -- PC/PNC
  'patrimonio',             -- PL
  'resultado'               -- receita/despesa analítica
);
CREATE TYPE financas.grupo_balanco AS ENUM ('AC','ANC','PC','PNC','PL','RES');
CREATE TYPE financas.tipo_lancamento AS ENUM (
  'abertura','normal','compra_cartao','pagamento_fatura','encargo_cartao',
  'transferencia','investimento','estorno','reclassificacao','antecipacao'
);
CREATE TYPE financas.papel_membro AS ENUM ('titular','membro','leitura');

-- ---------------------------------------------------------------------------
-- Família / membros (tenancy)
-- ---------------------------------------------------------------------------
CREATE TABLE financas.familias (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nome        text NOT NULL,
  criado_por  uuid NOT NULL DEFAULT auth.uid(),
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE financas.membros (
  familia_id  uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  user_id     uuid NOT NULL,
  papel       financas.papel_membro NOT NULL DEFAULT 'membro',
  created_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (familia_id, user_id)
);
CREATE INDEX ON financas.membros(user_id);

-- Funções de autorização (SECURITY DEFINER para não recursar em RLS)
CREATE OR REPLACE FUNCTION financas.eh_membro(p_familia uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM financas.membros m
                 WHERE m.familia_id = p_familia AND m.user_id = auth.uid());
$$;

CREATE OR REPLACE FUNCTION financas.pode_editar(p_familia uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM financas.membros m
                 WHERE m.familia_id = p_familia AND m.user_id = auth.uid()
                   AND m.papel IN ('titular','membro'));
$$;

-- ---------------------------------------------------------------------------
-- Classificação gerencial de caixa (grupo > subgrupo > categoria)
-- Separada do plano de contas: permite "Cartão — parcelas", "Transferências"
-- etc. sem criar contas contábeis fictícias.
-- ---------------------------------------------------------------------------
CREATE TABLE financas.categorias (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id  uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  pai_id      uuid REFERENCES financas.categorias(id),
  nivel       smallint NOT NULL CHECK (nivel BETWEEN 1 AND 3),
  codigo      text NOT NULL,
  nome        text NOT NULL,
  papel       text,               -- 'cartao_parcelas' | 'cartao_rotativo' | 'transferencia' | null
  ordem       int NOT NULL DEFAULT 0,
  ativo       boolean NOT NULL DEFAULT true,
  UNIQUE (familia_id, codigo),
  CHECK ((nivel = 1) = (pai_id IS NULL))
);
CREATE UNIQUE INDEX categorias_papel_uk ON financas.categorias(familia_id, papel) WHERE papel IS NOT NULL;

-- ---------------------------------------------------------------------------
-- Plano de contas (4 níveis: classe > grupo > subgrupo > analítica)
-- ---------------------------------------------------------------------------
CREATE TABLE financas.contas (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id    uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  pai_id        uuid REFERENCES financas.contas(id),
  codigo        text NOT NULL,
  nome          text NOT NULL,
  classe        financas.classe_conta NOT NULL,
  nivel         smallint NOT NULL CHECK (nivel BETWEEN 1 AND 4),
  analitica     boolean NOT NULL DEFAULT false,
  subtipo       financas.subtipo_conta NOT NULL DEFAULT 'sintetica',
  grupo_balanco financas.grupo_balanco NOT NULL,
  natureza      char(1) NOT NULL CHECK (natureza IN ('D','C')),
  categoria_id  uuid REFERENCES financas.categorias(id),   -- classificação de caixa
  ativo         boolean NOT NULL DEFAULT true,
  ordem         int NOT NULL DEFAULT 0,
  created_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (familia_id, codigo),
  CHECK ((nivel = 1) = (pai_id IS NULL)),
  CHECK (analitica = (subtipo <> 'sintetica')),
  CHECK (natureza = CASE WHEN classe IN ('ativo','despesa') THEN 'D' ELSE 'C' END)
);
CREATE INDEX ON financas.contas(familia_id, pai_id);

-- Coerência hierárquica: filho herda classe da raiz; pai é sintético; nível = pai+1
CREATE OR REPLACE FUNCTION financas.tg_contas_hierarquia() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_pai financas.contas;
BEGIN
  IF NEW.pai_id IS NOT NULL THEN
    SELECT * INTO v_pai FROM financas.contas WHERE id = NEW.pai_id;
    IF v_pai.familia_id <> NEW.familia_id THEN RAISE EXCEPTION 'Conta-pai de outra família'; END IF;
    IF v_pai.analitica THEN RAISE EXCEPTION 'Conta % é analítica e não pode ter subcontas', v_pai.codigo; END IF;
    IF v_pai.classe <> NEW.classe THEN RAISE EXCEPTION 'Classe da subconta deve ser igual à da conta-pai (%)', v_pai.classe; END IF;
    IF NEW.nivel <> v_pai.nivel + 1 THEN RAISE EXCEPTION 'Nível inválido: esperado %', v_pai.nivel + 1; END IF;
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.analitica IS DISTINCT FROM OLD.analitica
     AND EXISTS (SELECT 1 FROM financas.partidas p WHERE p.conta_id = NEW.id) THEN
    RAISE EXCEPTION 'Conta % já possui partidas; não pode virar sintética', NEW.codigo;
  END IF;
  RETURN NEW;
END $$;

-- ---------------------------------------------------------------------------
-- Cartões e faturas
-- ---------------------------------------------------------------------------
CREATE TABLE financas.cartoes (
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id             uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  conta_id               uuid NOT NULL UNIQUE REFERENCES financas.contas(id),  -- passivo (subtipo cartao)
  conta_pagamento_id     uuid REFERENCES financas.contas(id),                  -- disponível padrão
  nome                   text NOT NULL,
  bandeira               text,
  final_cartao           text,
  dia_fechamento         smallint NOT NULL CHECK (dia_fechamento BETWEEN 1 AND 31),
  dia_vencimento         smallint NOT NULL CHECK (dia_vencimento BETWEEN 1 AND 31),
  limite                 numeric(14,2),
  cor                    text,
  ativo                  boolean NOT NULL DEFAULT true,
  created_at             timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE financas.faturas (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id       uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  cartao_id        uuid NOT NULL REFERENCES financas.cartoes(id),
  referencia       date NOT NULL,          -- 1º dia do mês de vencimento
  data_fechamento  date NOT NULL,
  data_vencimento  date NOT NULL,
  observacao       text,
  UNIQUE (cartao_id, referencia),
  CHECK (data_vencimento >= data_fechamento),
  CHECK (referencia = date_trunc('month', data_vencimento)::date)
);

-- ---------------------------------------------------------------------------
-- Lançamentos (cabeçalho) e partidas
-- ---------------------------------------------------------------------------
CREATE TABLE financas.lancamentos (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id        uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  numero            bigint GENERATED ALWAYS AS IDENTITY,
  tipo              financas.tipo_lancamento NOT NULL DEFAULT 'normal',
  data_competencia  date NOT NULL,
  data_pagamento    date,                  -- liquidação financeira (null = sem caixa ainda)
  descricao         text NOT NULL CHECK (length(trim(descricao)) > 0),
  observacao        text,
  fatura_id         uuid REFERENCES financas.faturas(id),   -- pagamento_fatura / encargo_cartao
  estorno_de        uuid UNIQUE REFERENCES financas.lancamentos(id),
  liquidacao_de     uuid REFERENCES financas.lancamentos(id),     -- liquidação de lançamento de competência
  estornado         boolean NOT NULL DEFAULT false,
  id_externo        text,                  -- FITID OFX / hash CSV (deduplicação)
  conta_origem_id   uuid REFERENCES financas.contas(id),    -- conta do extrato de origem
  criado_por        uuid DEFAULT auth.uid(),
  created_at        timestamptz NOT NULL DEFAULT now(),
  CHECK (tipo NOT IN ('pagamento_fatura','encargo_cartao') OR fatura_id IS NOT NULL),
  CHECK ((tipo = 'estorno') = (estorno_de IS NOT NULL))
);
CREATE INDEX ON financas.lancamentos(familia_id, data_competencia);
CREATE INDEX ON financas.lancamentos(familia_id, data_pagamento);
CREATE INDEX ON financas.lancamentos(fatura_id);
CREATE UNIQUE INDEX lancamentos_dedup_uk
  ON financas.lancamentos(familia_id, conta_origem_id, id_externo) WHERE id_externo IS NOT NULL;

CREATE TABLE financas.partidas (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lancamento_id  uuid NOT NULL REFERENCES financas.lancamentos(id),
  familia_id     uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  conta_id       uuid NOT NULL REFERENCES financas.contas(id),
  debito         numeric(14,2) NOT NULL DEFAULT 0 CHECK (debito  >= 0),
  credito        numeric(14,2) NOT NULL DEFAULT 0 CHECK (credito >= 0),
  historico      text,
  CHECK ((debito = 0) <> (credito = 0))      -- exatamente um lado > 0
);
CREATE INDEX ON financas.partidas(lancamento_id);
CREATE INDEX ON financas.partidas(familia_id, conta_id);

-- ---------------------------------------------------------------------------
-- Compras parceladas no cartão (sub-razão de parcelas → faturas)
-- ---------------------------------------------------------------------------
CREATE TABLE financas.parcelas (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id          uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  lancamento_id       uuid NOT NULL REFERENCES financas.lancamentos(id),  -- a compra
  cartao_id           uuid NOT NULL REFERENCES financas.cartoes(id),
  numero              smallint NOT NULL CHECK (numero >= 1),
  total_parcelas      smallint NOT NULL CHECK (total_parcelas >= 1),
  valor               numeric(14,2) NOT NULL CHECK (valor >= 0),
  fatura_id           uuid NOT NULL REFERENCES financas.faturas(id),
  antecipada          boolean NOT NULL DEFAULT false,
  UNIQUE (lancamento_id, numero),
  CHECK (numero <= total_parcelas)
);
CREATE INDEX ON financas.parcelas(fatura_id);

-- ---------------------------------------------------------------------------
-- Trilha de reclassificação
-- ---------------------------------------------------------------------------
CREATE TABLE financas.reclassificacoes (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  familia_id     uuid NOT NULL REFERENCES financas.familias(id) ON DELETE CASCADE,
  partida_id     uuid NOT NULL REFERENCES financas.partidas(id),
  lancamento_id  uuid NOT NULL REFERENCES financas.lancamentos(id),
  conta_anterior uuid NOT NULL REFERENCES financas.contas(id),
  conta_nova     uuid NOT NULL REFERENCES financas.contas(id),
  origem         text NOT NULL,        -- 'manual' | 'massa' | 'regra:<id>'
  motivo         text,
  usuario        uuid DEFAULT auth.uid(),
  created_at     timestamptz NOT NULL DEFAULT now()
);

-- =============================================================================
-- INTEGRIDADE
-- =============================================================================

-- (1) Partida: conta analítica, ativa e da mesma família do lançamento
CREATE OR REPLACE FUNCTION financas.tg_partidas_validar() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_conta financas.contas; v_fam uuid; v_estornado boolean;
BEGIN
  SELECT familia_id, estornado INTO v_fam, v_estornado FROM financas.lancamentos WHERE id = NEW.lancamento_id;
  IF NEW.familia_id IS DISTINCT FROM v_fam THEN
    RAISE EXCEPTION 'Partida e lançamento de famílias diferentes';
  END IF;
  SELECT * INTO v_conta FROM financas.contas WHERE id = NEW.conta_id;
  IF v_conta.familia_id <> NEW.familia_id THEN RAISE EXCEPTION 'Conta de outra família'; END IF;
  IF NOT v_conta.analitica THEN
    RAISE EXCEPTION 'Conta % (%) é sintética: só contas analíticas recebem partidas', v_conta.codigo, v_conta.nome;
  END IF;
  IF TG_OP = 'INSERT' AND NOT v_conta.ativo THEN
    RAISE EXCEPTION 'Conta % está inativa', v_conta.codigo;
  END IF;
  RETURN NEW;
END $$;

-- (2) Imutabilidade: nada de DELETE; UPDATE só reclassifica conta (via função)
CREATE OR REPLACE FUNCTION financas.tg_partidas_imutavel() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'Exclusão de partidas é proibida. Use financas.estornar().';
  END IF;
  IF NEW.lancamento_id <> OLD.lancamento_id OR NEW.debito <> OLD.debito
     OR NEW.credito <> OLD.credito OR NEW.familia_id <> OLD.familia_id THEN
    RAISE EXCEPTION 'Partidas são imutáveis (valor/lado/lançamento). Use estorno.';
  END IF;
  IF NEW.conta_id <> OLD.conta_id
     AND coalesce(current_setting('financas.reclassificando', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Troca de conta só via financas.reclassificar() (gera trilha).';
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION financas.tg_lancamentos_imutavel() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'Exclusão de lançamentos é proibida. Use financas.estornar().';
  END IF;
  IF NEW.data_competencia <> OLD.data_competencia
     OR NEW.data_pagamento IS DISTINCT FROM OLD.data_pagamento
     OR NEW.tipo <> OLD.tipo OR NEW.familia_id <> OLD.familia_id
     OR NEW.fatura_id IS DISTINCT FROM OLD.fatura_id
     OR NEW.estorno_de IS DISTINCT FROM OLD.estorno_de
     OR NEW.liquidacao_de IS DISTINCT FROM OLD.liquidacao_de THEN
    RAISE EXCEPTION 'Datas, tipo e vínculos do lançamento são imutáveis. Use estorno.';
  END IF;
  IF OLD.estornado AND NOT NEW.estornado THEN
    RAISE EXCEPTION 'Estorno não pode ser desfeito';
  END IF;
  RETURN NEW;   -- descrição/observação podem ser corrigidas
END $$;

-- (3) Balanceamento — verificado no COMMIT (constraint trigger deferrable)
CREATE OR REPLACE FUNCTION financas.verificar_balanceamento(p_lancamento uuid)
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_d numeric; v_c numeric; v_n int; v_lc financas.lancamentos; v_disp int;
BEGIN
  SELECT * INTO v_lc FROM financas.lancamentos WHERE id = p_lancamento;
  IF NOT FOUND THEN RETURN; END IF;
  SELECT coalesce(sum(debito),0), coalesce(sum(credito),0), count(*)
    INTO v_d, v_c, v_n FROM financas.partidas WHERE lancamento_id = p_lancamento;
  IF v_n < 2 THEN
    RAISE EXCEPTION 'Lançamento #% "%" precisa de ao menos 2 partidas (tem %)', v_lc.numero, v_lc.descricao, v_n
      USING ERRCODE = 'check_violation';
  END IF;
  IF v_d <> v_c THEN
    RAISE EXCEPTION 'Lançamento #% "%" desbalanceado: débitos % ≠ créditos %', v_lc.numero, v_lc.descricao, v_d, v_c
      USING ERRCODE = 'check_violation';
  END IF;
  -- Competência × caixa: se mexe em disponível, pagamento = competência
  SELECT count(*) INTO v_disp FROM financas.partidas p JOIN financas.contas c ON c.id = p.conta_id
   WHERE p.lancamento_id = p_lancamento AND c.subtipo = 'disponivel';
  IF v_disp > 0 AND v_lc.data_pagamento IS DISTINCT FROM v_lc.data_competencia THEN
    RAISE EXCEPTION 'Lançamento #% movimenta disponível: data_pagamento (%) deve ser igual à data_competencia (%). Use financas.registrar() para desdobrar via contas a receber/pagar.',
      v_lc.numero, v_lc.data_pagamento, v_lc.data_competencia USING ERRCODE = 'check_violation';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION financas.tg_balanceamento() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF TG_TABLE_NAME = 'lancamentos' THEN
    PERFORM financas.verificar_balanceamento(NEW.id);
  ELSE
    PERFORM financas.verificar_balanceamento(coalesce(NEW.lancamento_id, OLD.lancamento_id));
  END IF;
  RETURN NULL;
END $$;

-- (4) Parcelas: Σ parcelas = crédito no cartão da compra; total_parcelas coerente
CREATE OR REPLACE FUNCTION financas.verificar_parcelas(p_lancamento uuid)
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_soma numeric; v_cred numeric; v_n int; v_tot int; v_cartao uuid; v_conta uuid; v_estornado boolean;
BEGIN
  SELECT coalesce(sum(valor),0), count(*), max(total_parcelas), min(cartao_id::text)::uuid
    INTO v_soma, v_n, v_tot, v_cartao FROM financas.parcelas WHERE lancamento_id = p_lancamento;
  IF v_n = 0 THEN RETURN; END IF;
  SELECT estornado INTO v_estornado FROM financas.lancamentos WHERE id = p_lancamento;
  SELECT conta_id INTO v_conta FROM financas.cartoes WHERE id = v_cartao;
  SELECT coalesce(sum(credito - debito),0) INTO v_cred FROM financas.partidas
   WHERE lancamento_id = p_lancamento AND conta_id = v_conta;
  IF v_n <> v_tot OR EXISTS (SELECT 1 FROM financas.parcelas WHERE lancamento_id = p_lancamento AND total_parcelas <> v_tot) THEN
    RAISE EXCEPTION 'Parcelas incoerentes: % registros para total_parcelas %', v_n, v_tot USING ERRCODE='check_violation';
  END IF;
  IF NOT v_estornado AND v_soma <> v_cred THEN
    RAISE EXCEPTION 'Soma das parcelas (%) ≠ valor lançado no cartão (%)', v_soma, v_cred USING ERRCODE='check_violation';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION financas.tg_parcelas() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  PERFORM financas.verificar_parcelas(coalesce(NEW.lancamento_id, OLD.lancamento_id));
  RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION financas.tg_parcelas_fatura() RETURNS trigger
LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_fc uuid;
BEGIN
  SELECT cartao_id INTO v_fc FROM financas.faturas WHERE id = NEW.fatura_id;
  IF v_fc <> NEW.cartao_id THEN RAISE EXCEPTION 'Parcela vinculada a fatura de outro cartão'; END IF;
  IF EXISTS (SELECT 1 FROM financas.v_faturas_base f WHERE f.id = NEW.fatura_id AND f.total_pago > 0)
     AND (TG_OP = 'INSERT' OR NEW.fatura_id <> OLD.fatura_id OR NEW.valor <> OLD.valor) THEN
    RAISE EXCEPTION 'Fatura já possui pagamento; não é possível incluir/alterar parcelas nela';
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.fatura_id <> OLD.fatura_id
     AND EXISTS (SELECT 1 FROM financas.v_faturas_base f WHERE f.id = OLD.fatura_id AND f.total_pago > 0) THEN
    RAISE EXCEPTION 'Parcela pertence a fatura já paga; não pode ser movida';
  END IF;
  RETURN NEW;
END $$;

-- ---------------------------------------------------------------------------
-- "Hoje" parametrizável (testes determinísticos): SET financas.hoje = 'AAAA-MM-DD'
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION financas.hoje() RETURNS date
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT coalesce(nullif(current_setting('financas.hoje', true), '')::date, current_date);
$$;

-- ---------------------------------------------------------------------------
-- Visão base das faturas (necessária ao trigger acima)
--   movimento     = itens (parcelas) + encargos − pagamentos da própria fatura
--   saldo_anterior = saldo da fatura ANTERIOR somente se ela já venceu sem
--                    quitação (rotativo); fatura futura ainda não vencida não
--                    rola (presume-se paga no vencimento — evita duplicar previsto)
--   total_fatura  = saldo_anterior + itens + encargos
--   saldo_aberto  = total_fatura − pagamentos; 0 se o saldo já rolou para a
--                   fatura seguinte (rolado = true)
-- Invariante: Σ saldo_aberto das faturas do cartão = saldo da conta do cartão
-- ---------------------------------------------------------------------------
CREATE VIEW financas.v_faturas_base WITH (security_invoker = true) AS
WITH RECURSIVE it AS (
  SELECT fatura_id, sum(valor) AS itens FROM financas.parcelas GROUP BY fatura_id
), mv AS (
  SELECT l.fatura_id,
         sum(p.credito - p.debito) FILTER (WHERE NOT eh_pag) AS encargos,
         sum(p.debito - p.credito) FILTER (WHERE eh_pag)     AS pago
    FROM (SELECT l.*, (l.tipo = 'pagamento_fatura'
                       OR (l.tipo = 'estorno' AND EXISTS (SELECT 1 FROM financas.lancamentos o
                                                           WHERE o.id = l.estorno_de AND o.tipo = 'pagamento_fatura'))) AS eh_pag
            FROM financas.lancamentos l WHERE l.fatura_id IS NOT NULL) l
    JOIN financas.faturas f ON f.id = l.fatura_id
    JOIN financas.cartoes c ON c.id = f.cartao_id
    JOIN financas.partidas p ON p.lancamento_id = l.id AND p.conta_id = c.conta_id
   GROUP BY l.fatura_id
), base AS (
  SELECT f.*, coalesce(it.itens,0)::numeric(14,2) AS itens, coalesce(mv.encargos,0)::numeric(14,2) AS encargos,
         coalesce(mv.pago,0)::numeric(14,2) AS total_pago,
         row_number() OVER (PARTITION BY f.cartao_id ORDER BY f.referencia) AS rn
    FROM financas.faturas f
    LEFT JOIN it ON it.fatura_id = f.id
    LEFT JOIN mv ON mv.fatura_id = f.id
), r AS (
  SELECT b.*, 0::numeric(14,2) AS saldo_anterior,
         (b.itens + b.encargos - b.total_pago)::numeric(14,2) AS saldo_bruto
    FROM base b WHERE b.rn = 1
  UNION ALL
  SELECT b.*, x.sa, (x.sa + b.itens + b.encargos - b.total_pago)::numeric(14,2)
    FROM r JOIN base b ON b.cartao_id = r.cartao_id AND b.rn = r.rn + 1
    CROSS JOIN LATERAL (SELECT CASE WHEN r.data_vencimento < financas.hoje() THEN r.saldo_bruto ELSE 0 END::numeric(14,2) AS sa) x
)
SELECT r.id, r.familia_id, r.cartao_id, r.referencia, r.data_fechamento, r.data_vencimento, r.observacao,
       r.itens, r.encargos, r.total_pago, r.saldo_anterior,
       (r.saldo_anterior + r.itens + r.encargos)::numeric(14,2) AS total_fatura,
       CASE WHEN rolado THEN 0 ELSE r.saldo_bruto END::numeric(14,2) AS saldo_aberto,
       rolado
  FROM r CROSS JOIN LATERAL (
    SELECT (r.data_vencimento < financas.hoje() AND r.saldo_bruto <> 0
            AND EXISTS (SELECT 1 FROM base n WHERE n.cartao_id = r.cartao_id AND n.rn = r.rn + 1)) AS rolado) z;

-- ---------------------------------------------------------------------------
-- Triggers
-- ---------------------------------------------------------------------------
CREATE TRIGGER contas_hierarquia BEFORE INSERT OR UPDATE ON financas.contas
  FOR EACH ROW EXECUTE FUNCTION financas.tg_contas_hierarquia();

CREATE TRIGGER partidas_validar BEFORE INSERT OR UPDATE ON financas.partidas
  FOR EACH ROW EXECUTE FUNCTION financas.tg_partidas_validar();
CREATE TRIGGER partidas_imutavel BEFORE UPDATE OR DELETE ON financas.partidas
  FOR EACH ROW EXECUTE FUNCTION financas.tg_partidas_imutavel();
CREATE TRIGGER lancamentos_imutavel BEFORE UPDATE OR DELETE ON financas.lancamentos
  FOR EACH ROW EXECUTE FUNCTION financas.tg_lancamentos_imutavel();

CREATE CONSTRAINT TRIGGER partidas_balanceamento
  AFTER INSERT OR UPDATE OR DELETE ON financas.partidas
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION financas.tg_balanceamento();
CREATE CONSTRAINT TRIGGER lancamentos_balanceamento
  AFTER INSERT ON financas.lancamentos
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION financas.tg_balanceamento();

CREATE TRIGGER parcelas_fatura BEFORE INSERT OR UPDATE ON financas.parcelas
  FOR EACH ROW EXECUTE FUNCTION financas.tg_parcelas_fatura();
CREATE CONSTRAINT TRIGGER parcelas_soma
  AFTER INSERT OR UPDATE OR DELETE ON financas.parcelas
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION financas.tg_parcelas();

-- =============================================================================
-- RLS
-- =============================================================================
ALTER TABLE financas.familias         ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.membros          ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.categorias       ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.contas           ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.cartoes          ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.faturas          ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.lancamentos      ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.partidas         ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.parcelas         ENABLE ROW LEVEL SECURITY;
ALTER TABLE financas.reclassificacoes ENABLE ROW LEVEL SECURITY;

CREATE POLICY familias_sel ON financas.familias FOR SELECT TO authenticated USING (financas.eh_membro(id));
CREATE POLICY familias_upd ON financas.familias FOR UPDATE TO authenticated USING (financas.pode_editar(id));
CREATE POLICY membros_sel  ON financas.membros  FOR SELECT TO authenticated USING (financas.eh_membro(familia_id));
-- inclusão/remoção de membros só via função (titular) — sem policy de escrita

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['categorias','contas','cartoes','faturas','lancamentos','partidas','parcelas'] LOOP
    EXECUTE format('CREATE POLICY %1$s_sel ON financas.%1$s FOR SELECT TO authenticated USING (financas.eh_membro(familia_id))', t);
    EXECUTE format('CREATE POLICY %1$s_ins ON financas.%1$s FOR INSERT TO authenticated WITH CHECK (financas.pode_editar(familia_id))', t);
    EXECUTE format('CREATE POLICY %1$s_upd ON financas.%1$s FOR UPDATE TO authenticated USING (financas.pode_editar(familia_id)) WITH CHECK (financas.pode_editar(familia_id))', t);
  END LOOP;
END $$;
-- Sem policy de DELETE em lancamentos/partidas: exclusão física impossível também por RLS.
CREATE POLICY categorias_del ON financas.categorias FOR DELETE TO authenticated USING (financas.pode_editar(familia_id));
CREATE POLICY cartoes_del    ON financas.cartoes    FOR DELETE TO authenticated USING (financas.pode_editar(familia_id));
CREATE POLICY reclass_sel    ON financas.reclassificacoes FOR SELECT TO authenticated USING (financas.eh_membro(familia_id));
-- Trilha: só grava durante financas.reclassificar(); sem UPDATE/DELETE (append-only)
CREATE POLICY reclass_ins    ON financas.reclassificacoes FOR INSERT TO authenticated
  WITH CHECK (financas.pode_editar(familia_id) AND current_setting('financas.reclassificando', true) = 'on');

GRANT USAGE ON SCHEMA financas TO authenticated;
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA financas TO authenticated;
REVOKE UPDATE ON financas.reclassificacoes FROM authenticated;
GRANT DELETE ON financas.categorias, financas.cartoes TO authenticated;
REVOKE ALL ON SCHEMA financas FROM anon;
-- service_role (Edge Functions: sync-cdi) — bypassa RLS por definição do Supabase
GRANT USAGE ON SCHEMA financas TO service_role;
GRANT SELECT ON ALL TABLES IN SCHEMA financas TO service_role;
