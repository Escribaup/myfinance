# Finanças Julio — Modelo contábil

> Finanças pessoais em partidas dobradas, regime de competência para o resultado e de caixa para o fluxo.
> Schema `financas` (Postgres/Supabase). Migrations em `supabase/migrations/2026122000000{1..7}_*.sql`; testes em `tests/`.

## 1. Entidades

| Entidade | Tabela | Papel |
|---|---|---|
| Família | `familias`, `membros` | Unidade de isolamento (RLS). Papéis: `titular` (tudo), `membro` (lança), `leitura` (só vê). |
| Plano de contas | `contas` | Árvore contábil de 4 níveis (`1` → `1.1` → `1.1.1` → `1.1.1.01`). Só a **analítica** (último nível) recebe partidas. `subtipo` define o comportamento (disponível, cartão, bens…). |
| Classificação gerencial | `categorias` | Árvore de 3 níveis usada no **fluxo de caixa** (grupo → subgrupo → categoria). Contas de resultado apontam para a categoria espelho; contas patrimoniais apontam para "Investimentos", "Bens", "Dívidas e cartões". |
| Lançamento | `lancamentos` | Cabeçalho: `data_competencia`, `data_pagamento`, tipo, descrição, fatura, vínculos (`estorno_de`, `liquidacao_de`), `id_externo` (dedup). |
| Partida | `partidas` | Linha D ou C: `CHECK (debito > 0 XOR credito > 0)`. |
| Cartão / fatura / parcela | `cartoes`, `faturas`, `parcelas` | Sub-razão do cartão: cada compra parcelada gera N parcelas vinculadas a N faturas. |
| Investimentos | `ativos`, `posicoes`, `cdi_diario`, `iof_regressivo` | Ativo = conta analítica em 1.1.2 ou 1.2.1 + parâmetros (indexador, % CDI, regime de IR). Posição = marcação a mercado datada. |
| Categorização | `regras`, `reclassificacoes`, `importacoes`, `importacao_itens` | Regras com prioridade, trilha imutável de reclassificação, staging de OFX/CSV. |

## 2. Plano de contas padrão (editável)

Carregado por `criar_familia()` via `carregar_plano_padrao()`. O usuário cria, renomeia e inativa contas em Configurações (`criar_conta` gera o próximo código entre irmãos). Contas com partidas não são apagadas, só inativadas.

```
1 ATIVO
  1.1 Ativo Circulante (AC)
    1.1.1 Disponível ............. 1.1.1.01 Conta corrente principal · .02 Carteira · .03 Conta digital
    1.1.2 Investimentos de liquidez (resgate ≤ 1 ano / liquidez diária)
    1.1.3 Valores a receber ...... 1.1.3.01 Valores a receber
  1.2 Ativo Não Circulante (ANC)
    1.2.1 Investimentos de longo prazo
    1.2.2 Bens ................... .01 Imóveis · .02 Veículos · .03 Eletrônicos e equipamentos · .04 Móveis
2 PASSIVO
  2.1 Passivo Circulante (PC)
    2.1.1 Cartões de crédito (uma analítica por cartão, criada por criar_cartao)
    2.1.2 Empréstimos de curto prazo
    2.1.3 Contas a pagar ......... 2.1.3.01 Contas a pagar
  2.2 Passivo Não Circulante (PNC)
    2.2.1 Empréstimos de longo prazo
    2.2.2 Financiamentos ......... .01 Imobiliário · .02 Veículo
3 PATRIMÔNIO LÍQUIDO
  3.1 Patrimônio ............... 3.1.1.01 Patrimônio de abertura (+ Resultado acumulado calculado)
4 RECEITAS
  4.01 Rendimentos do trabalho (Salário, 13º, Férias, Pró-labore, Freelas)
  4.02 Rendimentos financeiros (Rendimentos de aplicações, Dividendos, Descontos obtidos)
  4.03 Outras receitas
5 DESPESAS
  5.01 Moradia · 5.02 Alimentação · 5.03 Transporte · 5.04 Saúde · 5.05 Educação · 5.06 Lazer
  5.07 Família · 5.08 Compras pessoais · 5.09 Impostos e taxas · 5.10 Despesas financeiras
  5.11 Proteção (seguros) · 5.12 Outras despesas (5.12.1.01 Não classificado)
```

Cada grupo de despesa tem subgrupos e categorias (ex.: 5.02 Alimentação → 5.02.1 Supermercado → 5.02.1.01 Mercado, 5.02.1.03 Padaria e açougue; 5.02.2 Fora de casa → Restaurantes, Delivery). A lista completa está em `20261220000004_financas_plano_padrao.sql`.

Categorias gerenciais **só de fluxo** (não existem como contas de resultado): `P.1 Investimentos`, `P.2 Bens e patrimônio`, `P.3 Dívidas e cartões` (P.3.1.01 **Cartão — parcelas**, P.3.1.02 Cartão — rotativo, P.3.1.03 Pagamento não classificado), `P.4 Movimentações internas` (transferências, valores a receber/pagar, ajustes).

## 3. Invariantes garantidas pelo banco

| # | Regra | Mecanismo |
|---|---|---|
| I1 | Σ débitos = Σ créditos por lançamento, com ≥ 2 partidas | Constraint trigger **DEFERRABLE INITIALLY DEFERRED** (verificado no COMMIT) |
| I2 | Partida só em conta analítica, ativa e da mesma família | `tg_partidas_validar` |
| I3 | Lançamento e partidas imutáveis (sem UPDATE/DELETE de valores) | `tg_lancamentos_imutavel`, `tg_partidas_imutavel`, sem política DELETE |
| I4 | Correção = estorno (lançamento espelho vinculado por `estorno_de UNIQUE`) | `estornar()` |
| I5 | Lançamento que toca o **disponível** tem `data_pagamento = data_competencia` | I1 (mesmo trigger) |
| I6 | Σ parcelas = crédito no cartão da compra | `tg_parcelas` (deferido) |
| I7 | Parcela não entra em fatura que já tem pagamento | `tg_parcelas_fatura` |
| I8 | Razão do cartão = Σ saldo em aberto das faturas | `v_faturas_base` + teste T9 |
| I9 | Ativo = Passivo + PL em qualquer data | Consequência de I1; linha `T.CHK` do `balanco()` |
| I10 | Reclassificação só pela função, com trilha | GUC `financas.reclassificando` + política INSERT condicionada |
| I11 | Isolamento por família | RLS em todas as tabelas; `eh_membro()`/`pode_editar()` SECURITY DEFINER; views `security_invoker` |
| I12 | Usuário do app só grava em lançamentos, partidas, parcelas, faturas e posições **pelas RPCs** | Trigger `a00_rpc` exige a GUC local `financas.rpc`, ligada por cada RPC de escrita; o PostgREST não expõe `set_config` (migration 0008) |
| I13 | Partidas só entram na **transação que criou o lançamento** | `created_at` forçado para `now()`; trigger `a01_mesma_transacao` |
| I14 | Fatura: datas, referência e cartão imutáveis; fatura com movimento não é excluída | `tg_faturas_imutavel` |
| I15 | Reclassificação só entre contas de mesma natureza (receita↔receita, despesa↔despesa, despesa↔bens); nunca em lançamento estornado | `reclassificar()` |

## 4. Regras de lançamento

| Evento | Débito | Crédito | Datas |
|---|---|---|---|
| Saldo inicial | Disponível / Bens / Investimentos | 3.1.1.01 Patrimônio de abertura | comp = pag |
| Salário recebido | Disponível | 4.01.1.01 Salário | comp = pag |
| Salário competência dez, recebido 05/jan | 1.1.3.01 Valores a receber → depois Disponível | 4.01.1.01 → depois 1.1.3.01 | `registrar()` desdobra em 2 lançamentos ligados por `liquidacao_de` |
| Despesa à vista | Despesa | Disponível | comp = pag |
| Compra no cartão (1x ou Nx) | Despesa **ou** Bem (ex.: 1.2.2.03) — valor **integral** | 2.1.1.xx Cartão — valor integral | comp = data da compra; pag = vencimento da 1ª fatura |
| Pagamento de fatura (total ou parcial) | 2.1.1.xx Cartão | Disponível | comp = pag = data do pagamento |
| Juros / IOF / multa do cartão | 5.10.1.01 Juros cartão / 5.10.1.02 IOF | Cartão | encargo na fatura |
| Antecipação de parcelas com desconto | Cartão (desconto) | 4.02.1.03 Descontos obtidos | parcelas antecipadas vão para a fatura aberta |
| Aplicação | 1.1.2.xx / 1.2.1.xx Investimento | Disponível | — |
| Marcação a mercado | Investimento | 4.02.1.01 Rendimentos de aplicações | data da posição |
| Resgate | Disponível (líquido) + 5.09.1.03 IR + 5.10.1.02 IOF | Investimento (bruto) | — |
| Estorno | Espelho do original | Espelho do original | `estorno_de` |

**Compra no cartão — regra de fatura.** `fatura_da_compra(cartão, data)`: se `dia(data) ≥ dia_fechamento`, a compra cai na fatura do mês seguinte. A fatura é identificada pelo mês do vencimento; se `dia_vencimento ≤ dia_fechamento`, o vencimento é no mês seguinte ao fechamento. Parcelas: `valor/N` arredondado; o resto dos centavos vai na 1ª parcela. Parcela *k* vai para a fatura *k*.

**Fatura.** `total = saldo_anterior + itens (parcelas) + encargos − pagamentos`. O **saldo anterior (rotativo)** só existe se a fatura anterior **venceu** sem quitação; ele rola para a seguinte e a anterior passa a "rolada para o rotativo". Situações: aberta, fechada, vencida, paga, paga parcial, rolada, sem saldo.

**Estorno de compra parcelada:** as parcelas ainda não cobradas (faturas posteriores, sem pagamento) são trazidas para a fatura do estorno, onde se anulam com o crédito; o previsto das faturas futuras zera.

**Edição de parcelas** (sem violar imutabilidade, porque a parcela é sub-razão, não partida): `mover_parcela` (para outra fatura do mesmo cartão, sem pagamento, que feche depois da compra), `ajustar_parcelas` (redistribuir valores mantendo a soma), `antecipar_parcelas` (as últimas N, para a fatura aberta, com desconto opcional).

## 5. Demonstrações

- **Balanço** — `balanco(familia, data)`: saldos acumulados até a data por subtipo/grupo (AC: disponível, investimentos de liquidez, valores a receber; ANC: investimentos LP, bens; PC: cartões, empréstimos CP, contas a pagar; PNC: empréstimos LP, financiamentos; PL: patrimônio + **resultado acumulado** = Σ receitas − Σ despesas). Totais `T.A`, `T.P`, `T.PL` e `T.CHK` (deve ser 0).
- **DRE** — `dre(familia, ini, fim)`: contas 4 e 5 por **data de competência**.
- **Fluxo de caixa (método direto)** — `fluxo_caixa(familia, ini, fim)`: só lançamentos que tocam o disponível, por **data de pagamento**. A contrapartida define a categoria (contribuição C − D). Liquidações (`liquidacao_de`) herdam a categoria do lançamento de origem.
  **Pagamento de fatura** é rateado pela composição da fatura: parcelas de compras N > 1 → "Cartão — parcelas"; compras à vista → categoria da conta da despesa; saldo anterior → "Cartão — rotativo"; encargos → categoria do encargo.
  **Previsto**: saldo em aberto das faturas futuras, na data de vencimento. Saída em 4 níveis via `GROUPING SETS` (total, grupo, subgrupo, categoria) e `fluxo_caixa_detalhe()` para drill-down até o lançamento.

## 6. Caso B — conferência

| Item | Esperado | Obtido (`tests/1_caso_b.sql`) |
|---|---|---|
| Conta corrente 31/12 | 23.400 | 23.400,00 ✔ |
| Passivo cartão | 5.000 | 5.000,00 ✔ (= Σ faturas em aberto jan–mai) |
| Bens | 6.000 | 6.000,00 ✔ |
| DRE dez | receita 15.000, despesa 600, resultado 14.400 | ✔ |
| PL | 24.400 | ✔ |
| Ativo = Passivo + PL | 29.400 = 5.000 + 24.400 | ✔ (`T.CHK = 0`) |
| Fluxo dez | entradas 15.000, saídas 1.600 | ✔ (1.000 "Cartão — parcelas" + 600 "Mercado") |
| Previsto jan–mai/2027 | 1.000/mês em "Cartão — parcelas" | ✔ |

Saída completa em `docs/saida-testes.txt`.

## 7. Categorização

1. `normalizar(texto)`: minúsculas, sem acento, sem números de documento e datas, espaços colapsados.
2. **Regras** (`regras`): condição (`contem`, `comeca`, `termina`, `igual`, `regex`) sobre a descrição normalizada, filtros opcionais de conta de origem (extrato/cartão) e faixa de valor, conta destino, renomear descrição (opcional), **prioridade** (menor número vence; empate → regra criada antes). `regra_vencedora()` decide.
3. **Retroativa opcional**: `aplicar_regra(regra, retroativo := true)` reclassifica os lançamentos em que essa regra é a vencedora; cada troca grava `reclassificacoes` (antes, depois, motivo, usuário, data).
4. **Sugestão aprendida**: `sugerir_conta(descrição)` pontua contas usadas para a mesma descrição normalizada. Correções manuais pesam 3×, com decaimento exponencial por idade (peso × e^(−dias/365)). A regra tem precedência sobre a sugestão.
5. **Edição em massa**: `reclassificar_lancamentos(ids[], conta_nova, motivo)` (só troca contrapartida de resultado/bens; nunca disponível ou cartão).
6. **Importação OFX/CSV**: o front faz o parse e envia linhas a `importar_extrato()` (staging). Dedup: `FITID` quando existe (`f:`), senão `md5(conta, data, valor, descrição normalizada, ordinal)` (`h:`). Índice único em `lancamentos(familia, conta_origem, id_externo)`. `confirmar_importacao()` gera os lançamentos (banco → `registrar`; cartão → `compra_cartao`; crédito em cartão → encargo negativo; débito de banco para conta de cartão → `pagar_fatura`).

## 8. Alertas da Início (`inicio()`)

Fatura vencendo em ≤ 7 dias · fatura vencida · limite do cartão ≥ 80% · importação pendente de revisão · lançamentos em "Não classificado" · saldo disponível projetado negativo em 30 dias (saldo − faturas a vencer).

## 9. Investimentos × CDI — fórmulas

**Fonte do CDI.** Série SGS 12 do Banco Central, "Taxa de juros – CDI", em % ao dia, só dias úteis¹. Carga diária às 8h40 pelo n8n ("Finanças Julio — CDI diário"): busca do Banco Central desde 10 dias antes da última taxa e grava com `upsert_cdi`; repetir não duplica. A Edge Function `supabase/functions/sync-cdi` não foi implantada e fica como alternativa.

**CDI acumulado** entre as datas *i* e *f* (exclusivo em *f*), a um percentual *p* do CDI:

  `Fator(i, f, p) = Π_{d ∈ [i, f), d dia útil} (1 + p/100 · taxa_d/100)`  → `cdi_fator(i, f, p)`; CDI do período = `Fator(i, f, 100) − 1`.

**Rentabilidade (Dietz modificado)** de um ativo ou da carteira no período (i, f], com fluxos externos *F_k* (aplicações +, resgates −) nas datas *t_k*:

  `R = (V_f − V_i − Σ F_k) / (V_i + Σ F_k · w_k)`,  `w_k = (f − t_k) / (f − i)`

Períodos do painel: **mês** (do último dia do mês anterior até hoje), **12 meses**, **desde o início** (a partir de `data_inicio` do ativo, com V_i = 0 e o aporte inicial como fluxo).

**Tela (migration 0024).** `investimentos_tela(familia, data)` e `investimentos_serie(familia, inicio, fim)`:

- **Valor bruto e líquido** vêm da posição informada pelo banco (`registrar_posicoes`, diária). A posição não gera lançamento.
- **% do CDI** = ganho do ativo ÷ ganho que os mesmos aportes e resgates teriam a 100% do CDI. Aporte recente não distorce o percentual.
- `comparar_desde` define a data-base; `acompanha_cdi = false` mostra só o valor (cripto). O período termina no máximo no dia seguinte à última taxa do CDI, e o "no mês" fica vazio sem valor conhecido no começo do mês (migration 0025).
- **Rendimento contábil:** `lancar_rendimentos(familia, mes)` faz um lançamento por ativo e por mês encerrado (D investimento / C 4.02.1.01). Variação acima de 5% do saldo volta como `conferir`.
- Papel com saldo e sem cadastro fica em `ativos_externos` sem ativo, e a tela avisa.

**Simulador "Qual vale mais a pena" (migration 0026).** `simular_investimentos(valor, aplicacao, vencimento, opcoes, cdi, ipca)` compara de 2 a 4 opções e não grava nada:

- Impostos em `regras_ir_investimento`, por tipo e data de emissão. LCI, LCA, CRI, CRA e LIG: isentos se emitidos e integralizados até 31/12/2026; 5% depois (Lei 15.588/2026, arts. 36 a 38). IOF até 29 dias, com alíquota zero para LCA, CRA e CRI (Decreto 6.306/2007, art. 32, § 2º).
- `taxa_empate`: quanto a opção precisa pagar para igualar a melhor das outras. `equivale_cdb_cdi`: CDB em % do CDI com o mesmo líquido. `cdi_limite`: CDI médio até o qual a prefixada ou IPCA + ganha das opções em % do CDI.
- Simplificações: dias úteis = dias corridos × 252/365, CDI e IPCA constantes; sem custódia, marcação a mercado nem imposto mínimo da Lei 15.270/2025.

**Imposto por investimento (migration 0027).** `impostos_aplicacoes(familia, data)` devolve uma linha por aplicação com saldo e não grava nada:

- Os dados de compra (data, emissão, vencimento, valor) chegam pela posição diária e ficam em `ativos_externos`.
- Alíquotas e imposto são os da data pedida, sobre o último ganho conhecido. `proxima_queda` é o primeiro dia da faixa menor (181, 361 ou 721 dias), e só aparece se vier antes do vencimento. `economia_espera` considera só o ganho de hoje.
- `confere` compara o cálculo com bruto − líquido do banco na data da posição (tolerância de R$ 0,50, por causa da taxa do Tesouro). Centavos truncados, como nos bancos.
- Fundos e cripto voltam como `so_banco`; sem data ou valor de compra, `sem_dados_compra`.

**IR regressivo** sobre o rendimento (renda fixa), Lei 11.033/2004, art. 1º²³, vigente após a caducidade da MP 1.303/2025⁴⁵:

| Prazo da aplicação (dias corridos) | Alíquota |
|---|---|
| até 180 | 22,5% |
| 181 a 360 | 20% |
| 361 a 720 | 17,5% |
| acima de 720 | 15% |

Cálculo por **lote (PEPS)**: cada aplicação é um lote; no resgate, consome os lotes mais antigos. O rendimento atribuído a cada lote é rateado por `custo × dias`. IR do lote = (rendimento − IOF do lote) × alíquota(dias do lote). Regime `isento` (LCI/LCA) → IR 0.

**IOF regressivo** sobre o rendimento de resgates em menos de 30 dias, Decreto 6.306/2007, art. 32 e Anexo⁶: 96% no 1º dia, decrescendo até 3% no 29º e 0 a partir do 30º. A tabela fica em `iof_regressivo` (dado, não código), porque a fonte primária ainda não foi aberta na verificação.

**Líquido** = `bruto − IOF − IR` → `tributos_estimados(ativo, data)`.

Teste: `tests/4_investimentos.sql` (CDI sintético de 0,05% a.d., marcação em 20/12 e 31/12, IOF 25,28 e IR 10,11 conferidos à mão).

## 10. Ponte com o schema legado `investimentos` (julio-hub)

O schema `investimentos` **não é compatível** para reuso direto: não tem `user_id`/família, está com RLS desligado e guarda **snapshots de saldo** (`carteira`: classe, descrição livre, valor, data) em vez de ativos com fluxos. Também não registra datas de aplicação, então não dá para calcular IR por lote.

Ponte adotada (migration `0007`, criada só se `investimentos.carteira` existir no mesmo banco):

- `importar_carteira_legado(familia, somente_previa := true)` — **só `service_role`** (o legado não tem dono, então um usuário comum não pode lê-lo; o administrador indica a família de destino). Prévia linha a linha (destino e ação); com `false`, cria um ativo por posição e um lançamento de **abertura** (D investimento / C Patrimônio de abertura) na data do snapshot, além da posição inicial.
- Idempotente: `ativos.origem_legado` guarda o id da linha legada; segunda execução devolve "já importado".
- Classificação: descrição com cofrinho/caixinha/liquidez/selic → 1.1.2 (liquidez); demais → 1.2.1 (LP); LCA/LCI → regime isento; `caixa` é ignorado (deve ser lançado no disponível).
- O legado **não é alterado**. Depois da importação, a fonte de verdade passa a ser `financas`.
- Teste: `tests/6_ponte_legado.sql` (schema legado simulado com o formato real; 3 importados, balanço fecha).

## 11. Open Finance e importação automática (migration 0010)

**Decisão (20/12/2026).** O app não terá lançamento manual. Tudo entra por Open Finance ou por arquivo; à mão, no máximo uma despesa em dinheiro. A **data de início é 01/11/2026**. Não há chave de API da Belvo: a coleta é feita pelo **conector MCP da Belvo**, em uma tarefa agendada diária, e o lote vai para `financas.sincronizar_open_finance()`, que roda só com `service_role`/`postgres`.

**Estrutura.**
- `config_familia(data_inicio, documentos_proprios[])` guarda a data de início e os CPFs/CNPJs da família, usados para reconhecer Pix entre contas próprias.
- `contas_externas` liga a conta do provedor à conta ou ao cartão do plano e controla a abertura e a última sincronização.
- `transacoes_externas` guarda as transações brutas. A chave `(família, fonte, transaction_id)` deduplica. O status vale `pendente`, `lancada`, `espelho`, `anterior`, `ignorada` ou `erro`.
- `mapa_categoria_externa` liga categoria/subcategoria Belvo a uma conta do plano. Só as categorias confiáveis vêm semeadas.
- `lancamentos.revisado` e `lancamentos.origem_externa`: tudo que é importado nasce `revisado = false`, a não ser quando uma regra decide a categoria.

**Regras da sincronização.**
| Situação | Tratamento |
|---|---|
| Transação `PENDING` | ignorada; só entra `PROCESSED` |
| Compra parcelada no cartão | O Nubank manda todas as parcelas, futuras inclusive, cada uma com seu id. Elas viram **um** lançamento, agrupadas por conta + `transacted_at` + nº de parcelas (0011: no Nubank real, cada parcela pode vir com descrição e cartão virtual diferentes). Parcela que faltar é extrapolada mês a mês; parcela que chegar depois só é vinculada. |
| Compra anterior a 01/11/2026 | Entra como **saldo de abertura** (D Patrimônio de abertura / C cartão), só com as parcelas em faturas a partir de nov/26. Se todas já venceram, a transação fica `anterior`. |
| Crédito/estorno no cartão | `encargo_cartao` na fatura informada, para revisar |
| Pagamento de fatura | O lado do cartão (`PAGAMENTO_FATURA`) gera o pagamento e o débito correspondente na conta vira `espelho`, sem duplicar. O pagamento abate a **fatura mais antiga com saldo**, mesmo ainda aberta, como o banco faz com o pagamento antecipado (0011). Se o lado do cartão não chegar em 7 dias, o pagamento é criado a partir da conta. |
| Pix para CPF/CNPJ próprio | 1.1.3.03 "Transferências entre contas próprias" (revisado) |
| Conta corrente | abertura = saldo informado − Σ movimentos desde a data de início (uma vez) |
| Categoria | Ordem: regra → histórico **revisado** (≥ 60%) → mapa do provedor (no cartão; na conta, só para investimentos) → 5.12.1.01 "Não classificado" |
| Erro em um item | Marcado `erro` com a mensagem; os demais seguem, e a Início ganha o alerta `sincronizacao`. |

**Conciliação.** Cada chamada devolve `saldo_app`, `saldo_provedor` e `diferenca`. No cartão, o saldo do provedor é o limite usado, que inclui parcelas futuras.

**Revisão no app.** `marcar_revisado(ids)` aceita a sugestão. `reclassificar`/`reclassificar_lancamentos` passaram a aceitar origem "Não classificado" para receita, despesa ou ativo, e ativo↔ativo entre investimentos, valores a receber e bens; quem reclassifica também revisa. `inicio()` ganhou o alerta `revisar` e o campo `para_revisar`.

**OFX/CSV.** Continuam pelo pipeline `importar_extrato` → `confirmar_importacao` (0006), com a mesma deduplicação por `id_externo`.

**Testes.** Suítes `tests/8_open_finance.sql` (fixture no formato Belvo/Nubank) e `tests/9_open_finance_ajustes.sql` (ajustes da 0011).

**Carga inicial real (20–21/12/2026).** 59 transações da conta e 259 do cartão (Belvo guarda 12 meses: 22/12/2025 a 17/12/2026), gravadas com `_stage_belvo` e processadas com `sincronizar_open_finance(..., '[]')`.
- Conta Nubank: saldo do app R$ 374,89 = saldo Belvo (diferença 0). 56 lançadas e 3 espelhos de pagamento de fatura.
- Cartão Ultravioleta: 92 lançadas e 167 anteriores ao início. Duas correções:
  1. Os pagamentos antecipados de 13/11 (R$ 6.226,67) e 15/12 (R$ 4.076,73) tinham caído na fatura errada. Foram estornados e relançados nas faturas 11/2026 e 12/2026; a regra FIFO da 0011 evita a repetição.
  2. A fatura 11/2026 do Nubank soma R$ 6.275,47, e as transações disponíveis só R$ 6.250,57. Os R$ 24,90 são parcela de compra anterior à janela de 12 meses do Open Finance e entraram como "Saldo de abertura — parcelas anteriores ao histórico" (D 3.1.1.01 / C cartão).
- Resultado: limite usado no app R$ 20.932,79 × Belvo R$ 20.932,81. Os R$ 0,02 restantes são centavos fracionários das faturas Nubank (ex.: 4.287,8021).

**Itaú (21/12/2026, migration 0012).** O Itaú identifica pagamento de fatura de outra forma. No cartão vem um crédito "PAGAMENTO DEBITO AUTOMATICO" ou "PAGAMENTO COM SALDO", e não `PAGAMENTO_FATURA`. Na conta vem categoria *Credits & Loans / Credit Card*. A 0012 isola essas regras em `_of_pag_cartao`/`_of_pag_conta`. Outra diferença: no Itaú, as parcelas de uma compra repetem a data da compra e trazem `bill_forecast_date` (AAAA-MM).
- Cartão Personnalité Black: 136 lançadas e 1 anterior. Diferença 0 (R$ 36.551,92).
- Cartão Uniclass Platinum: 37 lançadas e 1 anterior. Diferença 0 (R$ 2.050,87). O pagamento antecipado de R$ 535,73 (14/12) caiu pela FIFO na fatura 12/2026, mas pertence à de 01/2027. Ele foi estornado e relançado com `pagar_fatura` na fatura certa, e as transações externas foram religadas ao novo lançamento.
- Conta corrente: 108 lançadas e 5 espelhos, que são os 5 pagamentos de fatura casados com os cartões. A abertura é de R$ 783,07, o saldo de 31/10 no extrato do banco. A sincronização usou o saldo de 18/12 (R$ 29.418,99), último dia que a Belvo trouxe. O saldo da conta em `list_accounts` já inclui os lançamentos de 19/12, que só chegam na carga seguinte. **Lição:** o saldo que se informa à sincronização tem de ser da mesma data da última transação recebida.
- Cofrinhos Itaú são CDBs. Foi criada a conta 1.1.2.03 "Itaú Cofrinhos (CDB)" e uma regra (prioridade 10, "COFRINHOS", só na conta Itaú) que trata aplicação e resgate como transferência, e não como receita ou despesa.
- Abertura dos Cofrinhos em 01/11: R$ 270.637,54 **brutos**. A conta parte do saldo bruto de 30/11 no app (200.886,33), tira o rendimento de novembro (2.083,93), soma os resgates de novembro (84.835,14) e tira as aplicações (13.000,00). Os rendimentos brutos entram em 4.02.1.01 no fim de cada período informado pelo app: 2.083,93 em 30/11 e 1.330,42 em 17/12. Conferência: o saldo do app é de 200.886,33 em 30/11 e 202.216,75 em 17/12, igual ao do banco. O IR (diferença entre bruto e líquido, R$ 982,61 em 19/12) só é reconhecido no resgate.

**XP (21/12/2026, migrations 0013 e 0014).** A XP organiza a fatura de outro jeito que Nubank e Itaú, e por isso `contas_externas.modo_fatura = 'vencimento'` no cartão XP:
- A fatura de cada transação vem de `bill_due_date` (mês do vencimento). Sem ela, a fatura sai da `accounting_date` pelo dia de fechamento. `bill_forecast_date` é ignorada.
- O fechamento é o 5º dia útil antes do vencimento (dia 15): 07/10, 09/11, 08/12. No app, o cartão ficou com fechamento no dia 9.
- Parcelas: todas repetem a `date` da compra original. A 1ª parcela pode vir com centavos a mais (ex.: 337,17 × 337,10) e com a data 1 dia depois (data UTC). Da 2ª em diante, a descrição vem com cidade e "BR". A 0014 (`_of_reagrupar`) junta essas parcelas por nº de parcelas, 22 primeiros caracteres da descrição, valor a menos de R$ 1 e data a ±1 dia.
- Pagamento: no cartão vem "Pagamento de fatura" ou "Pgto fatura"; na conta vem "PAGAMENTO DE FATURA" (boleto), que vira espelho.
- Como as parcelas carregam a data original, a carga inicial precisou do histórico inteiro que a Belvo guarda (22/12/2025 em diante): 768 transações, 279 lançadas e 489 anteriores ao início.
- Resultado: faturas 11/2026 (R$ 9.008,27) e 12/2026 (R$ 10.666,85) iguais às da XP e quitadas; fatura 01/2027 em aberto com R$ 10.908,91. A Belvo não entregou as parcelas 9 e 10 de uma compra de 10x; a extrapolação as recriou, e a parcela 10 fecha a fatura de novembro.
- Conciliação do cartão: app R$ 34.649,52 × Belvo R$ 34.914,14 (−264,62), em análise: provavelmente compras recentes que a Belvo ainda não entregou.
- Conta XP: abertura de R$ 4,53, 2 Pix próprios lançados, 2 pagamentos de fatura como espelho e diferença 0 (R$ 9,41 em 14/12).
- 1.1.3.03 passou de +10.930,00 para −8.750,00. Os Pix que entraram na XP (13/11 R$ 9.010,00 e 14/12 R$ 10.670,00) casam com saídas do Itaú. A diferença vem de dois recebimentos com origem no BB, conta ainda não conectada: R$ 4.000,00 no Nubank em 18/11 e R$ 4.750,00 no Itaú em 09/12. O BB só recebe honorários de serviço autônomo prestado à SEFA-PR, paga a tarifa e repassa o restante para o Itaú ou o Nubank. Com o BB conectado, o saldo zerou.

**Banco do Brasil (21/12/2026).** Conta 1.1.1.07 "BB — conta". O BB só recebe os honorários de serviço autônomo prestado à SEFA-PR (crédito "Recebimento Fornecedor", pagador Governo do Paraná), paga a tarifa do pacote e repassa o restante por Pix para o Itaú ou o Nubank. Duas regras, de prioridade 10 e só nessa conta: "RECEBIMENTO FORNECEDOR" vai para 4.01.2.02 "Honorários e serviços" e "TARIFA PACOTE" vai para 5.09.2.01 "Tarifas bancárias". O honorário entra pelo valor **líquido** creditado. O bruto, com IRRF/INSS retidos, fica para quando houver informe ou RPA.
- Carga: 10 transações, 6 lançadas e 4 anteriores ao início. Abertura de R$ 145,45. Saldo de R$ 129,58 em 21/12, igual ao do BB (diferença 0).
- Os Pix de 18/11 (R$ 4.000,00) e 09/12 (R$ 4.750,00) casaram com as entradas no Nubank e no Itaú, e 1.1.3.03 zerou.

**Caixa (21/12/2026).** Duas contas no app, as duas no grupo disponível, porque `vincular_conta_externa` só aceita disponível ou cartão:
- "1.1.1.08 Caixa — conta": conta corrente, saldo de −R$ 187,67 (no cheque especial; limite de R$ 2.000). 7 transações lançadas e 5 anteriores ao início.
- "1.1.1.09 Caixa — poupança": R$ 175,48. 4 lançadas e 2 anteriores; os créditos de valor zero não entram.
- Regras (prioridade 10, cada uma só na conta dela): "MENSALIDADE CESTA" vai para 5.09.2.01, "COBRANCA DE JUROS" para 5.10.1.04, "DEBITO DE IOF" para 5.10.1.02, e "CREDITO JUROS"/"CORRECAO MONETARIA" (poupança) para 4.02.1.01. "SEGURADORA" (seguro de vida/saúde) fica para revisão.
- Ficaram de fora: o cheque especial, que já aparece no saldo negativo da conta, e o empréstimo com garantia de imóvel, quitado (120 de 120 parcelas).
- Diferença 0 nas duas contas.

## 12. Deploy e reversão

- **UP**: aplicar `0001` a `0014` em ordem (Supabase CLI `supabase db push` ou `apply_migration`). Expor o schema `financas` na API (Settings → API → Exposed schemas) ou criar wrappers em `public`.
- **DOWN**: `20261220000001_financas_core.down.sql` → `DROP SCHEMA financas CASCADE` (destrutivo; fazer `pg_dump -n financas` antes). Não toca no `investimentos` legado.
- **Deploy feito em 20/12/2026 no julio-hub (sxlbzazyezogjkfpadwn)**: o schema antigo `financas` foi renomeado para `financas_legado` (as views `public.financas_*_view` continuam funcionando), e depois foram aplicadas as migrations `0001` a `0009`. O caso B foi testado no banco real como `authenticated`, com os dados desfeitos ao final, e bateu em todos os valores. A trava de escrita foi testada numa transação separada: a escrita direta é recusada e a ponte é negada para `authenticated`. DOWN completo: `DROP SCHEMA financas CASCADE; ALTER SCHEMA financas_legado RENAME TO financas;`.
- **0027 (imposto por investimento)**: 5 colunas em `ativos_externos`, `registrar_posicoes` recriada e `impostos_aplicacoes`. DOWN no cabeçalho, testado. Aguardando aprovação para aplicar.
- **0026 (simulador de investimentos)**: tabela `regras_ir_investimento` e 3 funções de cálculo. DOWN no cabeçalho. Aplicada no julio-hub em 27/12/2026.
- **0014 (XP: reagrupamento tolerante de parcelas)**: `_of_reagrupar` e `sincronizar_open_finance` recriada. DOWN: reaplicar a função da 0013 e `DROP FUNCTION financas._of_reagrupar(uuid,text,text)`. Aplicada no julio-hub em 21/12/2026.
- **0013 (XP: modo de fatura por vencimento)**: coluna `contas_externas.modo_fatura`, `_of_ref_fatura` e `grupo_externo` com modo, padrões de pagamento da XP. DOWN no cabeçalho. Aplicada no julio-hub em 21/12/2026.
- **0012 (pagamento de fatura multibanco)**: `_of_pag_cartao`, `_of_pag_conta` e `sincronizar_open_finance` recriada. DOWN no cabeçalho (reaplicar a função da 0010 e DROP das duas auxiliares). Aplicada no julio-hub em 21/12/2026.
- **0011 (ajustes da carga real)**: `grupo_externo`, `_stage_belvo`, `_of_pagamento` FIFO. DOWN no cabeçalho.
- **0010 (Open Finance)**: DOWN no cabeçalho da própria migration (DROP das funções e tabelas novas, DROP das colunas `revisado`/`origem_externa` após recriar `v_razao`; reaplicar `reclassificar()` de 0002, `sugerir_conta()` e `inicio()` de 0006).
- **Front**: projeto Lovable "Finanças Julio" (40653d7d-7404-4b98-b62b-e17499188ccb), no workspace iDVL. Ele consome o schema pelo cliente externo.
- **Testes locais**: `tests/run.sh` (Postgres 16; cria o banco `financas_test`, aplica stubs de `auth`, migrations e as 12 suítes).

───────────────────────────────────────
**NOTAS E VERIFICAÇÃO** (detalhes em `docs/fact-check.md`)

¹ 🟢 VERDADEIRO — Fonte nível 2 (BCB): API SGS, série 12 — https://api.bcb.gov.br/dados/serie/bcdata.sgs.12/dados/ultimos/1?formato=json
² 🟢 VERDADEIRO — Fonte nível 2 (Planalto): Lei nº 11.033/2004, art. 1º — https://www.planalto.gov.br/ccivil_03/_ato2004-2006/2004/lei/l11033.htm
³ 🟢 VERDADEIRO — Fonte nível 2 (Câmara dos Deputados): Lei 11.033/2004, norma atualizada — https://www2.camara.leg.br/legin/fed/lei/2004/lei-11033-21-dezembro-2004-535177-normaatualizada-pl.pdf
⁴ 🟢 QUASE VERDADEIRO — Fonte nível 3 (InfoMoney): "MP 1.303 cai no Congresso: veja como fica a tributação dos investimentos agora" — https://www.infomoney.com.br/minhas-financas/mp-1-303-cai-no-congresso-veja-como-fica-a-tributacao-dos-investimentos-agora/
⁵ 🟢 QUASE VERDADEIRO — Fonte nível 3 (InvestNews): "Com o fim da MP 1.303, veja como fica o IR sobre cada tipo de investimento" — https://investnews.com.br/investimentos/com-o-fim-da-mp-1-303-veja-como-fica-o-ir-sobre-cada-tipo-de-investimento/
⁶ ⚪ SEM PROVAS em nível 1–2 (página oficial não aberta) — Decreto 6.306/2007 compilado: https://www.planalto.gov.br/ccivil_03/_ato2007-2010/2007/decreto/d6306compilado.htm
───────────────────────────────────────
