-- DOWN: estorna toda a carga (nada é apagado)
DO $$ DECLARE r record; BEGIN
 FOR r IN SELECT id,data_competencia d FROM financas.lancamentos WHERE familia_id=current_setting('t.fam')::uuid AND id_externo LIKE 'h:%' AND NOT estornado AND estorno_de IS NULL
  ORDER BY (tipo='pagamento_fatura') DESC, numero DESC LOOP PERFORM financas.estornar(r.id,'Desfazer carga do histórico',r.d); END LOOP; END $$;
SET CONSTRAINTS ALL IMMEDIATE;
