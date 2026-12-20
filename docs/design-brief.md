# Finanças Julio — Design brief

> App de finanças pessoais em partidas dobradas. Público: uma família (titular + membros), uso diário no celular e fechamento mensal no desktop.
> Atualizado em 20/12/2026.

## 1. Referências e o que copiar de cada uma

A pesquisa foi feita nas páginas de produto e nas centrais de ajuda públicas de cada app. A coluna "Não copiar" registra o que não serve para um app contábil.

| App | O que copiar | Onde entra no Finanças Julio | Não copiar |
|---|---|---|---|
| **Copilot Money** ([copilot.money](https://www.copilot.money)) | Fila **"Para revisar"**: toda transação importada entra pendente até o usuário confirmar; a sugestão de categoria fica visível na própria linha e é aceita com 1 toque. A sugestão melhora com as correções do usuário. Edição em massa a partir de seleção múltipla. Número-herói "livre para gastar" no topo. | Início → card "Para revisar (N)"; Lançamentos → filtro `pendentes`; `financas.sugerir_conta()` com peso 3× para correções. Herói da Início = saldo disponível − fatura aberta. | Visual "lifestyle" com muita ilustração; categorias sem hierarquia contábil. |
| **Monarch Money** ([monarchmoney.com](https://www.monarchmoney.com)) | Regras executadas **em ordem de prioridade**, com a opção explícita "aplicar também às transações existentes" (retroativa). Revisão por membro da família. Relatórios de fluxo com drill-down por categoria. | Regras: campo `prioridade` + checkbox "Aplicar aos lançamentos existentes" (`aplicar_regra(retroativo => true)`); trilha em `reclassificacoes`. Fluxo de caixa: clique no subtotal abre o nível seguinte. | Orçamento "flex" (fora do escopo do MVP). |
| **Mobills** ([mobills.com.br](https://www.mobills.com.br)) e apps de bancos BR (Nubank, Itaú) | Linguagem brasileira de cartão: **fatura aberta / fechada / vencida / paga**, "melhor dia de compra", **parcelas X/N** na própria linha, antecipação **da última para a primeira** com desconto. Fechamento alguns dias antes do vencimento. | Cartões e faturas: chips de situação vindos de `v_faturas.situacao`; linha "Notebook 2/6"; botão "Antecipar parcelas" (`antecipar_parcelas`, sempre as últimas). | Gamificação, metas com emoji. |
| **Organizze** ([organizze.com.br](https://www.organizze.com.br)) | Simplicidade do lançamento rápido: valor → categoria → conta, com data de hoje por padrão. Pouca informação na tela principal. | `lancar_rapido()` — 3 toques: valor, categoria (grade com as 8 mais usadas), conta/cartão. | — (não encontrei material público específico além do produto; uso só o padrão de lançamento) |
| **Kinvo** ([kinvo.com.br](https://kinvo.com.br)) | Carteira **comparada a benchmark** (CDI) com rentabilidade no mês, em 12 meses e desde o início; **% do CDI** = retorno da carteira ÷ retorno do CDI no período. Gráfico de linha carteira × CDI. | Investimentos × CDI: `painel_investimentos()` (mês, 12m, início), colunas bruto/líquido de IR, % CDI bruto e líquido. | Excesso de indicadores de renda variável (fora do escopo). |
| **Actual Budget** ([actualbudget.org/docs](https://actualbudget.org/docs/)) | **Atalhos de teclado** no desktop (novo lançamento, navegação na tabela, `?` lista os atalhos). Tabela densa editável inline. Ações em massa em seleção. Importação OFX/CSV com conciliação. | Desktop: atalhos (seção 4), Razão como tabela densa com edição inline da categoria; importação com staging (`importar_extrato` → revisão → `confirmar_importacao`). | Orçamento envelope (o app é contábil, não envelope). |

## 2. Princípios

1. **Contábil por dentro, simples por fora.** O usuário vê "Mercado — R$ 600 — Cartão Nubank". O banco grava D Despesa / C Cartão. Débito e crédito aparecem só no Razão e no Balanço.
2. **Competência e caixa sempre visíveis.** Todo lançamento mostra duas datas quando são diferentes ("compra 15/12 · paga 28/01").
3. **Nada some.** Não existe "excluir": existe **estornar**, com o par vinculado visível.
4. **3 toques no celular** para as 3 ações diárias: lançar gasto, ver fatura, revisar pendentes.
5. **Densidade no desktop.** 32 px por linha de tabela, colunas numéricas alinhadas à direita em `tabular-nums`.

## 3. Arquitetura de navegação

**Mobile (≤ 768 px)** — barra inferior fixa com 5 itens, área de toque ≥ 44 px:

| Ícone | Destino | Toques até a ação |
|---|---|---|
| Início | Saldo, PL, fatura aberta, alertas, "Para revisar" | 0 |
| Lançamentos | Razão com busca e filtros | 1 |
| **＋** (FAB central) | Lançamento rápido: valor → categoria → conta | 3 até salvar |
| Cartões | Faturas por cartão, parcelas, pagar fatura | 1 até a fatura, 3 até pagar |
| Mais | Fluxo de caixa, Balanço e DRE, Investimentos, Regras, Importar, Configurações | 2 |

Sem rolagem horizontal: tabelas viram **listas de cartões** (descrição + valor na 1ª linha, conta/categoria + data na 2ª). Relatórios largos (fluxo de 12 meses) mostram **um mês por vez** com seletor de mês, e o drill-down abre em bottom sheet.

**Desktop (≥ 1024 px)** — sidebar esquerda com os 8 módulos + barra de comando.

## 4. Atalhos de teclado (desktop)

| Tecla | Ação |
|---|---|
| `N` | Novo lançamento |
| `C` | Nova compra no cartão |
| `/` | Buscar |
| `G` `I` / `G` `L` / `G` `C` / `G` `F` / `G` `B` | Ir para Início / Lançamentos / Cartões / Fluxo / Balanço |
| `J` `K` | Linha seguinte / anterior na tabela |
| `X` | Selecionar linha (seleção múltipla) |
| `E` | Editar categoria das selecionadas |
| `R` | Marcar como revisado |
| `Ctrl/⌘ K` | Paleta de comandos |
| `?` | Lista de atalhos |

## 5. Design system (tokens)

Fonte: **Inter** (UI) com `font-variant-numeric: tabular-nums` em todo valor; **JetBrains Mono** só para códigos de conta (`5.02.1.01`). Escala *major second* (1,125): 12 · 14 · 16 · 18 · 20 · 24 · 32. Raio 8 px (cards) / 6 px (inputs). Espaçamento base 4 px.

Cores como variáveis HSL do shadcn/ui (nunca hex no componente). Contraste calculado pela fórmula WCAG 2.x contra o fundo e contra a superfície:

| Token | Escuro (padrão) | Contraste fundo / superfície | Claro | Contraste fundo / superfície |
|---|---|---|---|---|
| `--background` | `#0E1116` | — | `#FFFFFF` | — |
| `--card` | `#161B22` | — | `#F6F8FA` | — |
| `--foreground` | `#E6EDF3` | 16,00 / 14,64 | `#1F2328` | 15,80 / 14,84 |
| `--muted-foreground` | `#9DA7B3` | 7,76 / 7,09 | `#59636E` | 6,11 / 5,74 |
| `--positivo` (receita, entrada) | `#3FB950` | 7,44 / 6,81 | `#1A7F37` | 5,08 / 4,77 |
| `--negativo` (despesa, saída, passivo) | `#F47067` | 6,63 / 6,06 | `#CF222E` | 5,36 / 5,03 |
| `--alerta` (vencendo, limite) | `#D29922` | 7,49 / 6,85 | `#9A6700` | 4,87 / 4,57 |
| `--primary` | `#58A6FF` | 7,49 / 6,85 | `#0969DA` | 5,19 / 4,88 |

Todos ≥ 4,5:1 (AA texto normal). **Cor nunca é o único sinal**: valores negativos levam sinal "−" e, nas faturas, a situação também aparece em texto no chip.

Formatação (pt-BR): `Intl.NumberFormat('pt-BR', {style:'currency', currency:'BRL'})` → `R$ 23.400,00`; datas `dd/mm/aaaa`; mês de referência `dez/2026`; percentuais com vírgula (`104,3% do CDI`).

## 6. Telas — conteúdo mínimo

| Tela | Conteúdo | Fonte de dados |
|---|---|---|
| **Início** | Herói: saldo disponível; cards: PL, fatura aberta de cada cartão (valor + vencimento), alertas, "Para revisar (N)", mini-gráfico PL 12 meses | `inicio()`, `evolucao_pl()` |
| **Lançamentos / Razão** | Lista filtrável (período, conta, categoria, pendentes); detalhe mostra partidas D/C, datas, fatura, trilha de reclassificação; estornar | `v_razao`, `lancamentos`, `partidas`, `reclassificacoes` |
| **Cartões e faturas** | Por cartão: limite usado, faturas com situação, itens com X/N, saldo anterior/rotativo, encargos, pagamentos; pagar (total/parcial), mover/ajustar/antecipar parcelas | `v_faturas`, `v_fatura_itens`, `pagar_fatura`, `antecipar_parcelas`, `mover_parcela` |
| **Fluxo de caixa** | 3 níveis (grupo → subgrupo → categoria) com subtotais; realizado × previsto; drill-down até os lançamentos | `fluxo_caixa()`, `fluxo_caixa_detalhe()` |
| **Balanço e DRE** | Balanço AC/ANC/PC/PNC/PL com linha de conferência = 0; DRE por competência com comparativo mensal | `balanco()`, `dre()` |
| **Investimentos × CDI** | Por ativo e carteira: saldo bruto, IR/IOF estimados, líquido, rentabilidade mês/12m/início, % CDI | `painel_investimentos()`, `tributos_estimados()` |
| **Regras de categorização** | Lista ordenável por prioridade, prévia de quantos lançamentos casam, aplicar retroativo, log | `regras`, `aplicar_regra()`, `reclassificacoes` |
| **Configurações** | Plano de contas (árvore editável), contas, cartões, membros da família, importar extrato | `v_contas_arvore`, `criar_conta`, `criar_cartao`, `adicionar_membro`, `importar_extrato` |

## 7. Estados obrigatórios

Cada tela tem **carregando** (skeleton), **vazio** (texto que explica o próximo passo + botão), **erro** (mensagem do banco traduzida + "tentar de novo") e **sem permissão** (membro `leitura` não vê botões de escrita). Erros de integridade do banco (ex.: "Lançamento não balanceado") são exibidos como estão, porque já vêm em pt-BR.
