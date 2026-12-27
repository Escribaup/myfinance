-- =============================================================================
-- Finanças Julio — 0026 · Simulador "Qual vale mais a pena" (ISSUE-28, parte 1)
--
-- Só acrescenta: 1 tabela de regras de imposto (global, leitura) e 3 funções de cálculo.
-- Não grava lançamentos e não altera dados nem funções existentes.
--
-- Base legal:
--   IR regressivo ......... Lei 11.033/2004, art. 1º (financas.aliquota_ir)
--   5% (LCI/LCA/CRI/CRA/LIG) Lei 15.588/2026, arts. 36 a 38 e 40, IV: vale para títulos emitidos ou
--                           integralizados a partir de 01/01/2027; os anteriores seguem isentos
--   IOF até 29 dias ....... Decreto 6.306/2007, art. 32; alíquota zero para LCA, CRA (§ 2º, V) e CRI (§ 2º, VI)
--
-- Simplificações: dias úteis = dias corridos × 252/365; CDI e IPCA constantes no prazo; sem custódia,
-- marcação a mercado nem imposto mínimo da Lei 15.270/2025.
--
-- DOWN:
--   DROP FUNCTION financas.simular_investimentos(numeric, date, date, jsonb, numeric, numeric);
--   DROP FUNCTION financas._regra_ir(text, date, integer);
--   DROP FUNCTION financas.cdi_atual_aa();
--   DROP TABLE financas.regras_ir_investimento;
-- =============================================================================

CREATE TABLE financas.regras_ir_investimento (
  tipo         text NOT NULL CHECK (tipo IN ('cdb','tesouro','lci','lca','cri','cra','lig')),
  emissao_de   date NOT NULL,              -- vale para títulos emitidos a partir desta data, até a próxima linha do tipo
  aliquota     numeric(5,2) CHECK (aliquota BETWEEN 0 AND 100),  -- vazio = tabela regressiva
  cobra_iof    boolean NOT NULL,
  base_legal   text NOT NULL,
  PRIMARY KEY (tipo, emissao_de)
);
INSERT INTO financas.regras_ir_investimento (tipo, emissao_de, aliquota, cobra_iof, base_legal) VALUES
 ('cdb',    '1900-01-01', NULL, true,  'Lei 11.033/2004, art. 1º'),
 ('tesouro','1900-01-01', NULL, true,  'Lei 11.033/2004, art. 1º'),
 ('lci',    '1900-01-01', 0,    true,  'Lei 11.033/2004, art. 3º, e Lei 15.588/2026, art. 38'),
 ('lca',    '1900-01-01', 0,    false, 'Lei 11.033/2004, art. 3º, e Lei 15.588/2026, art. 38'),
 ('cri',    '1900-01-01', 0,    false, 'Lei 11.033/2004, art. 3º, e Lei 15.588/2026, art. 38'),
 ('cra',    '1900-01-01', 0,    false, 'Lei 11.033/2004, art. 3º, e Lei 15.588/2026, art. 38'),
 ('lig',    '1900-01-01', 0,    true,  'Lei 13.097/2015, art. 90, e Lei 15.588/2026, art. 38'),
 ('lci',    '2027-01-01', 5,    true,  'Lei 15.588/2026, art. 36'),
 ('lca',    '2027-01-01', 5,    false, 'Lei 15.588/2026, art. 36'),
 ('cri',    '2027-01-01', 5,    false, 'Lei 15.588/2026, art. 36'),
 ('cra',    '2027-01-01', 5,    false, 'Lei 15.588/2026, art. 36'),
 ('lig',    '2027-01-01', 5,    true,  'Lei 15.588/2026, art. 36');
ALTER TABLE financas.regras_ir_investimento ENABLE ROW LEVEL SECURITY;
CREATE POLICY regras_ir_sel ON financas.regras_ir_investimento FOR SELECT TO authenticated USING (true);
REVOKE ALL ON financas.regras_ir_investimento FROM PUBLIC, anon, authenticated;
GRANT SELECT ON financas.regras_ir_investimento TO authenticated;
GRANT ALL ON financas.regras_ir_investimento TO service_role;

-- Última taxa diária do CDI anualizada (252 dias úteis): preenche a tela
CREATE FUNCTION financas.cdi_atual_aa()
RETURNS TABLE (data date, taxa_aa numeric) LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT c.data, round((power(1 + c.taxa / 100, 252) - 1) * 100, 2)
    FROM financas.cdi_diario c ORDER BY c.data DESC LIMIT 1;
$$;

-- Alíquotas (em fração) de um tipo, conforme emissão e prazo em dias corridos
CREATE FUNCTION financas._regra_ir(p_tipo text, p_emissao date, p_dias integer)
RETURNS TABLE (ir numeric, iof numeric, base_legal text) LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT coalesce(r.aliquota, financas.aliquota_ir(p_dias)) / 100,
         CASE WHEN r.cobra_iof THEN financas.aliquota_iof(p_dias) ELSE 0 END / 100, r.base_legal
    FROM financas.regras_ir_investimento r
   WHERE r.tipo = p_tipo AND r.emissao_de <= p_emissao ORDER BY r.emissao_de DESC LIMIT 1;
$$;

-- p_opcoes: 2 a 4 itens {nome, tipo, indexador: cdi|pre|ipca, taxa, emissao}. taxa = % do CDI ou % a.a.
-- Sem "emissao", usa a data da aplicação. p_cdi e p_ipca em % a.a.; p_cdi vazio usa o CDI atual.
CREATE FUNCTION financas.simular_investimentos(p_valor numeric, p_aplicacao date, p_vencimento date,
  p_opcoes jsonb, p_cdi numeric DEFAULT NULL, p_ipca numeric DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE
  v_dias int; v_du numeric; d numeric; v_cdi numeric := p_cdi; o jsonb; r record; i int := 0;
  v_tipo text; v_idx text; v_taxa numeric; v_emissao date; f numeric; bruto numeric; iof numeric; ir numeric;
  res jsonb := '[]'; saida jsonb := '[]'; a jsonb; b jsonb; v_alvo numeric; v_empate numeric; v_cdb numeric; v_limite numeric; g numeric; k record;
BEGIN
  IF p_valor IS NULL OR p_valor <= 0 OR p_valor > 1e12 THEN RAISE EXCEPTION 'Informe um valor maior que zero.'; END IF;
  IF p_aplicacao IS NULL OR p_vencimento IS NULL OR p_vencimento <= p_aplicacao THEN
    RAISE EXCEPTION 'O vencimento precisa ser depois da aplicação.'; END IF;
  v_dias := p_vencimento - p_aplicacao;
  IF v_dias > 14610 THEN RAISE EXCEPTION 'O prazo máximo é de 40 anos.'; END IF;
  IF p_opcoes IS NULL OR jsonb_typeof(p_opcoes) <> 'array' OR jsonb_array_length(p_opcoes) NOT BETWEEN 2 AND 4 THEN
    RAISE EXCEPTION 'Informe de 2 a 4 opções.'; END IF;
  IF v_cdi IS NULL THEN SELECT c.taxa_aa INTO v_cdi FROM financas.cdi_atual_aa() c; END IF;
  IF v_cdi IS NULL OR v_cdi <= 0 OR v_cdi > 100 THEN RAISE EXCEPTION 'Informe o CDI entre 0 e 100%% ao ano.'; END IF;
  IF p_ipca < -10 OR p_ipca > 100 THEN RAISE EXCEPTION 'Informe a inflação entre -10 e 100%% ao ano.'; END IF;
  v_du := v_dias * 252 / 365.0;
  d := power(1 + v_cdi / 100, 1 / 252.0) - 1;

  FOR o IN SELECT x FROM jsonb_array_elements(p_opcoes) x LOOP
    i := i + 1;
    v_tipo := lower(o->>'tipo'); v_idx := lower(o->>'indexador'); v_taxa := (o->>'taxa')::numeric;
    v_emissao := coalesce(nullif(o->>'emissao', '')::date, p_aplicacao);
    IF v_emissao > p_aplicacao THEN RAISE EXCEPTION 'Opção %: a emissão não pode ser depois da aplicação.', i; END IF;
    IF v_taxa IS NULL OR v_taxa < 0 OR v_taxa > (CASE WHEN v_idx = 'cdi' THEN 500 ELSE 100 END) THEN
      RAISE EXCEPTION 'Opção %: taxa inválida.', i; END IF;
    SELECT * INTO r FROM financas._regra_ir(v_tipo, v_emissao, v_dias);
    IF NOT FOUND THEN RAISE EXCEPTION 'Opção %: tipo de investimento inválido.', i; END IF;
    CASE v_idx
      WHEN 'cdi' THEN f := power(1 + d * v_taxa / 100, v_du);
      WHEN 'pre' THEN f := power(1 + v_taxa / 100, v_du / 252);
      WHEN 'ipca' THEN
        IF p_ipca IS NULL THEN RAISE EXCEPTION 'Informe a inflação esperada para comparar opções de IPCA +.'; END IF;
        f := power((1 + p_ipca / 100) * (1 + v_taxa / 100), v_du / 252);
      ELSE RAISE EXCEPTION 'Opção %: tipo de taxa inválido.', i;
    END CASE;
    bruto := round(p_valor * (f - 1), 2);
    iof := round(bruto * r.iof, 2);
    ir := round((bruto - iof) * r.ir, 2);
    res := res || jsonb_build_object('ordem', i, 'nome', coalesce(nullif(o->>'nome', ''), upper(v_tipo)), 'tipo', v_tipo,
      'indexador', v_idx, 'taxa', v_taxa, 'emissao', v_emissao, 'rendimento_bruto', bruto, 'iof', iof, 'ir', ir,
      'aliquota_ir', r.ir * 100, 'aliquota_iof', r.iof * 100, 'base_legal', r.base_legal,
      'rendimento_liquido', bruto - iof - ir, 'valor_final', p_valor + bruto - iof - ir,
      'liquido_aa', round((power(1 + (f - 1) * (1 - r.iof) * (1 - r.ir), 365.0 / v_dias) - 1) * 100, 2),
      -- fator líquido exato, para desempate e pontos de empate
      '_n', (f - 1) * (1 - r.iof) * (1 - r.ir));
  END LOOP;

  FOR a IN SELECT x FROM jsonb_array_elements(res) x ORDER BY (x->>'_n')::numeric DESC, (x->>'ordem')::int LOOP
    SELECT * INTO r FROM financas._regra_ir(a->>'tipo', (a->>'emissao')::date, v_dias);
    -- Quanto esta opção precisa pagar para empatar com a melhor das outras
    SELECT max((x->>'_n')::numeric) INTO v_alvo FROM jsonb_array_elements(res) x WHERE x->>'ordem' <> a->>'ordem';
    g := 1 + v_alvo / ((1 - r.iof) * (1 - r.ir));
    v_empate := CASE a->>'indexador'
      WHEN 'cdi' THEN (power(g, 1 / v_du) - 1) / d
      WHEN 'pre' THEN power(g, 252 / v_du) - 1
      ELSE power(g, 252 / v_du) / (1 + p_ipca / 100) - 1 END * 100;
    -- CDB em % do CDI que daria o mesmo líquido
    SELECT * INTO k FROM financas._regra_ir('cdb', p_aplicacao, v_dias);
    v_cdb := (power(1 + (a->>'_n')::numeric / ((1 - k.iof) * (1 - k.ir)), 1 / v_du) - 1) / d * 100;
    -- Prefixada ou IPCA +: CDI médio até o qual ela ganha de todas as opções em % do CDI
    v_limite := NULL;
    IF a->>'indexador' <> 'cdi' THEN
      FOR b IN SELECT x FROM jsonb_array_elements(res) x WHERE x->>'indexador' = 'cdi' AND (x->>'taxa')::numeric > 0 LOOP
        SELECT * INTO k FROM financas._regra_ir(b->>'tipo', (b->>'emissao')::date, v_dias);
        g := 1 + (a->>'_n')::numeric / ((1 - k.iof) * (1 - k.ir));
        v_limite := least(v_limite, (power(1 + (power(g, 1 / v_du) - 1) / ((b->>'taxa')::numeric / 100), 252) - 1) * 100);
      END LOOP;
    END IF;
    saida := saida || (a - '_n' || jsonb_build_object('posicao', jsonb_array_length(saida) + 1,
      'taxa_empate', round(v_empate, 2), 'equivale_cdb_cdi', round(v_cdb, 2), 'cdi_limite', round(v_limite, 2),
      'diferenca_melhor', round((saida->0->>'rendimento_liquido')::numeric - (a->>'rendimento_liquido')::numeric, 2)));
  END LOOP;
  saida := jsonb_set(saida, '{0,diferenca_melhor}', '0');

  RETURN jsonb_build_object('valor', p_valor, 'aplicacao', p_aplicacao, 'vencimento', p_vencimento, 'dias', v_dias,
    'cdi_aa', v_cdi, 'ipca_aa', p_ipca,
    'empate', (saida->0->>'rendimento_liquido')::numeric = (saida->1->>'rendimento_liquido')::numeric, 'opcoes', saida);
END $$;

REVOKE EXECUTE ON FUNCTION financas.cdi_atual_aa(), financas._regra_ir(text, date, integer),
  financas.simular_investimentos(numeric, date, date, jsonb, numeric, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION financas.cdi_atual_aa(), financas._regra_ir(text, date, integer),
  financas.simular_investimentos(numeric, date, date, jsonb, numeric, numeric) TO authenticated, service_role;
