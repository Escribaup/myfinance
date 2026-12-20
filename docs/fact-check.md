# Fact-check: série do CDI, IR regressivo e IOF

Protocolo ai-fact-checker (Identificar → Provar → Avaliar → Veredito). Data-base: 20/12/2026.

> **Limite desta verificação.** O container de desenvolvimento não alcança `planalto.gov.br` nem `api.bcb.gov.br`, porque a rede do ambiente bloqueia. As fontes oficiais foram localizadas por busca web, com URL e trecho, mas a página **não foi aberta na íntegra**. Onde só havia fontes secundárias, o carimbo foi rebaixado.

## Exibit A: afirmações

| # | Tipo | Afirmação usada no app |
|---|---|---|
| A1 | 🔬 Técnico | A série SGS 12 do BCB é a "Taxa de juros – CDI", em % ao dia, só em dias úteis. Endpoint: `api.bcb.gov.br/dados/serie/bcdata.sgs.12/dados?formato=json&dataInicial=dd/MM/aaaa&dataFinal=dd/MM/aaaa` |
| A2 | 🏛️ Institucional | IR de renda fixa (Lei 11.033/2004, art. 1º): até 180 dias, 22,5%; de 181 a 360, 20%; de 361 a 720, 17,5%; acima de 720, 15% |
| A3 | 🏛️ Institucional | A tabela regressiva de IR **continua vigente** em 2026. A MP 1.303/2025, que a substituiria por alíquota única, perdeu eficácia |
| A4 | 📊 Quantitativo | IOF sobre o rendimento de resgates com menos de 30 dias (Decreto 6.306/2007, art. 32 e Anexo): 96% no 1º dia, 93, 90, 86, 83, 80, 76, 73, 70, 66, 63, 60, 56, 53, 50, 46, 43, 40, 36, 33, 30, 26, 23, 20, 16, 13, 10, 6, 3% no 29º dia, e 0 a partir do 30º |
| A5 | 🔬 Técnico | Desde 26/03/2025, a API SGS exige filtro de datas para séries diárias, com janela máxima de 10 anos por consulta |

## Exibits B e C: provas e avaliação

| # | Fonte | Nível | Resultado |
|---|---|---|---|
| A1 | Resposta viva da API `bcdata.sgs.12/dados/ultimos/1`, surfaced pela busca: 0,050788 em 14/12/2026 | 2 🟢 | ✅ Série e endpoint existem. O valor de ~0,05 é compatível com % a.d. |
| A1 | Guia técnico (Medium) e metodologia poupareviver: "% a.d.", anualização (1 + d)^252 | 5 🔴 | ✅ Indício que corrobora a unidade |
| A2 | Planalto, texto da Lei 11.033/2004. A busca pelo trecho literal "22,5% … prazo de até 180" retornou a página oficial | 2 🟢 | ✅ Faixas e alíquotas coincidem |
| A2 | Câmara dos Deputados, PDF da norma atualizada | 2 🟢 | ✅ |
| A3 | InfoMoney e InvestNews: a MP 1.303 caiu na Câmara (251 × 193) e a tabela regressiva está mantida | 3 🟡 | ✅ |
| A3 | Agregador LegJur: "art. 1º revogado pela MP 1.303" | 5 🔴 | ⚠️ Está desatualizado, porque a revogação nunca produziu efeito após a caducidade |
| A4 | Planalto, Decreto 6.306/2007 compilado (URL localizada, conteúdo não aberto) | 2 | 🚫 Não lido |
| A4 | Blogs de investimento (Despezzas, Meelion, Patrimo) citando o art. 32 e o Anexo: de 96% a 0% em dias corridos | 5 🔴 | ✅ São consistentes entre si, mas não bastam como prova |
| A5 | Página da série 11 (Selic) no portal de dados abertos do BCB | 2 🟢 | ⚠️ Comprovado para a série 11. Vale para a 12 por analogia |

## Exibit D: veredito

| # | Carimbo |
|---|---|
| A1 | 🟢 **VERDADEIRO** |
| A2 | 🟢 **VERDADEIRO** |
| A3 | 🟢 **QUASE VERDADEIRO**. A vigência foi confirmada por imprensa de nível 3. Falta conferir o ato declaratório de encerramento de vigência no Congresso |
| A4 | ⚪ **SEM PROVAS** em nível 1–2. Há indício forte e consistente em nível 5 |
| A5 | 🟡 **MISTO**. Confirmado para a série 11 e aplicado à 12 por cautela |

**Placar:** 2 verdadeiros · 1 quase verdadeiro · 1 misto · 0 falso · 1 sem provas
**Classificação: 🟡 USE COM CAUTELA**, apenas por causa do item A4.

**Recomendação e mitigação no app:**
- A tabela de IOF fica em `financas.iof_regressivo`, editável só por administrador. Não está fixa no código. Ação pendente: conferir o Anexo do Decreto 6.306/2007 no Planalto e marcar a tabela como verificada.
- As alíquotas de IR estão em `financas.aliquota_ir()`. Se houver mudança legal, como uma nova MP ou lei de reforma da tributação da renda, basta trocar uma função.
- A Edge Function `sync-cdi` sempre envia `dataInicial` e `dataFinal`, em janelas de no máximo 1 ano.

───────────────────────────────────────
**NOTAS E VERIFICAÇÃO**

¹ 🟢 VERDADEIRO. Fonte nível 2 (BCB): API SGS, série 12. https://api.bcb.gov.br/dados/serie/bcdata.sgs.12/dados/ultimos/1?formato=json
² 🟢 VERDADEIRO. Fonte nível 2 (Planalto): Lei nº 11.033/2004, art. 1º. https://www.planalto.gov.br/ccivil_03/_ato2004-2006/2004/lei/l11033.htm
³ 🟢 VERDADEIRO. Fonte nível 2 (Câmara dos Deputados): Lei 11.033/2004, norma atualizada. https://www2.camara.leg.br/legin/fed/lei/2004/lei-11033-21-dezembro-2004-535177-normaatualizada-pl.pdf
⁴ 🟢 QUASE VERDADEIRO. Fonte nível 3 (InfoMoney): "MP 1.303 cai no Congresso: veja como fica a tributação dos investimentos agora". https://www.infomoney.com.br/minhas-financas/mp-1-303-cai-no-congresso-veja-como-fica-a-tributacao-dos-investimentos-agora/
⁵ 🟢 QUASE VERDADEIRO. Fonte nível 3 (InvestNews): "Com o fim da MP 1.303, veja como fica o IR sobre cada tipo de investimento". https://investnews.com.br/investimentos/com-o-fim-da-mp-1-303-veja-como-fica-o-ir-sobre-cada-tipo-de-investimento/
⁶ ⚪ SEM PROVAS (nível 1–2 não aberto). Decreto 6.306/2007, compilado: https://www.planalto.gov.br/ccivil_03/_ato2007-2010/2007/decreto/d6306compilado.htm. Indício de nível 5: https://despezzas.com/blog/iof-resgate-antes-30-dias
⁷ 🟡 MISTO. Fonte nível 2 (BCB, dados abertos, série 11): https://dadosabertos.bcb.gov.br/dataset/11-taxa-de-juros---selic
───────────────────────────────────────
