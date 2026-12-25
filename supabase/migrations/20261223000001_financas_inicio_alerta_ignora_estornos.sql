-- Aplicada no julio-hub em 23/12/2026 (versão 20261223100313); versionada aqui depois.
-- UP: alerta nao_classificado de financas.inicio ignora lançamentos de estorno.
-- DOWN: remover "AND l.estorno_de IS NULL" do mesmo trecho.
DO $mig$
DECLARE
  v_def text := pg_get_functiondef('financas.inicio(uuid)'::regprocedure);
  v_de text := 'c.codigo = ''5.12.1.01'' AND NOT l.estornado HAVING';
  v_para text := 'c.codigo = ''5.12.1.01'' AND NOT l.estornado AND l.estorno_de IS NULL HAVING';
BEGIN
  IF (length(v_def) - length(replace(v_def, v_de, ''))) / length(v_de) <> 1 THEN
    RAISE EXCEPTION 'Trecho esperado não encontrado exatamente uma vez em financas.inicio';
  END IF;
  EXECUTE replace(v_def, v_de, v_para);
END $mig$;
