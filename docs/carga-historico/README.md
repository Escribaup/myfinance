# Carga do histórico (jan–out/2026)

Aplicada no julio-hub em 26/12/2026, em uma única transação, após ensaio local.

- `up.sql`: lê `financas._hist_carga` (tabela temporária, já removida) e grava lançamentos, partidas e parcelas. Os dados não ficam no repositório.
- `down.sql`: estorna toda a carga. Nada é apagado. Requer `t.fam` com o id da família e a sessão de um usuário titular.
- Todo lançamento da carga tem `id_externo` começando com `h:`.
- As aberturas de 01/11/2026 foram mantidas e anuladas por um lançamento inverso (`h:substituicao`). A abertura válida passou a ser a de 01/01/2026.
- Compras parceladas que passam de outubro foram divididas: as parcelas até outubro ficam nas faturas, e as demais entram só no saldo do cartão, porque as faturas de novembro em diante já as tinham.
- Valores calculados e compras da reforma ficam com `origem_externa` nula, para a classificação automática não os alterar.
