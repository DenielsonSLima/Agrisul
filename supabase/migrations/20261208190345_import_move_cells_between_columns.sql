BEGIN;

-- The linked-edits dispatcher authorizes the actor, locks the document and
-- reconciles contract loads once, after both columns have been written.
CREATE FUNCTION billing_private.import_move_cells(
 p_document public.billing_import_documents, p_payload jsonb
) RETURNS jsonb
LANGUAGE plpgsql SET search_path='' AS $$
DECLARE
 d public.billing_import_documents:=p_document;
 fields jsonb:=d.profile_snapshot->'fields';
 origin_key text:=p_payload->>'sourceKey';
 target_key text:=p_payload->>'targetKey';
 target_type text;
 changed_keys text[]:=ARRAY[origin_key,target_key];
 equipment_keys constant text[]:=ARRAY['COD_EQUIPAMENTO_TRANSPORTE','COD_EQUIPAMENTO_COMPARTIMENTO'];
 ids uuid[];
 moved_ids uuid[]:='{}';
 entry record;
 group_edit record;
 proposed jsonb;
 plot_result jsonb;
 expected_values jsonb:='{}';
 moved_value text;
BEGIN
 PERFORM billing_private.request_payload(p_payload,ARRAY['id','sourceKey','targetKey','entryIds','expectedUpdatedAt','overwrite']);
 IF d.status<>'open' THEN RAISE EXCEPTION 'Reabra a importação antes de mover valores.' USING ERRCODE='23514'; END IF;
 IF nullif(p_payload->>'expectedUpdatedAt','')::timestamptz IS DISTINCT FROM d.updated_at THEN
  RAISE EXCEPTION 'A importação mudou. Confira os valores e recorte novamente.' USING ERRCODE='PT409';
 END IF;

 SELECT f->>'type' INTO target_type FROM jsonb_array_elements(fields) f WHERE f->>'key'=target_key;
 IF target_type IS NULL OR origin_key=target_key
  OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(fields) f WHERE f->>'key'=origin_key) THEN
  RAISE EXCEPTION 'Escolha duas colunas diferentes do documento.' USING ERRCODE='22023';
 END IF;
 IF changed_keys && ARRAY['NUMERO_ANALISE','COD_ENTRADA'] THEN
  RAISE EXCEPTION 'Número da análise e sequência de entrada usam regras próprias e não podem ser movidos.' USING ERRCODE='22023';
 END IF;
 IF changed_keys @> equipment_keys THEN
  RAISE EXCEPTION 'Equipamento e Compartimento compartilham o mesmo valor e não podem ser movidos entre si.' USING ERRCODE='22023';
 END IF;
 IF jsonb_typeof(p_payload->'entryIds') IS DISTINCT FROM 'array'
  OR coalesce(jsonb_typeof(p_payload->'overwrite'),'boolean')<>'boolean' THEN
  RAISE EXCEPTION 'Confira as linhas recortadas.' USING ERRCODE='22023';
 END IF;
 IF jsonb_array_length(p_payload->'entryIds') NOT BETWEEN 1 AND 3000 THEN
  RAISE EXCEPTION 'Selecione entre 1 e 3000 linhas.' USING ERRCODE='22023';
 END IF;
 SELECT array_agg(DISTINCT value::uuid) INTO ids FROM jsonb_array_elements_text(p_payload->'entryIds');
 IF cardinality(ids)<>jsonb_array_length(p_payload->'entryIds')
  OR (SELECT count(*) FROM public.billing_import_entries e
      WHERE e.owner_id=d.owner_id AND e.document_id=d.id AND e.id=ANY(ids))<>cardinality(ids) THEN
  RAISE EXCEPTION 'A seleção contém linhas repetidas ou fora deste documento.' USING ERRCODE='22023';
 END IF;

 FOR entry IN
  SELECT e.id,billing_private.import_values_json(d.owner_id,e.id) AS vals
  FROM public.billing_import_entries e
  WHERE e.owner_id=d.owner_id AND e.document_id=d.id AND e.id=ANY(ids)
  ORDER BY e.position,e.id
 LOOP
  IF coalesce(btrim(entry.vals->>origin_key),'')='' THEN CONTINUE; END IF;
  moved_value=billing_private.import_equipment_value(entry.vals->>origin_key,target_type);
  IF NOT coalesce((p_payload->>'overwrite')::boolean,false)
   AND coalesce(entry.vals->>target_key,'') NOT IN ('',moved_value) THEN
   RAISE EXCEPTION 'Confirme a substituição dos valores da coluna de destino.' USING ERRCODE='23514';
  END IF;
  proposed=entry.vals||jsonb_build_object(origin_key,'',target_key,moved_value);
  proposed=billing_private.import_mirror_equipment_values(fields,proposed,entry.vals,changed_keys);
  PERFORM billing_private.import_store_values(d.owner_id,entry.id,fields,proposed,false);
  moved_ids=array_append(moved_ids,entry.id);
  expected_values=expected_values||jsonb_build_object(entry.id::text,proposed->>target_key);
 END LOOP;
 IF cardinality(moved_ids)=0 THEN
  RAISE EXCEPTION 'As células recortadas estão vazias.' USING ERRCODE='22023';
 END IF;

 IF 'COD_TALHAO'=ANY(changed_keys)
  AND fields @> jsonb_build_array(jsonb_build_object('key','AREA')) THEN
  FOR group_edit IN
   SELECT vals->>'COD_TALHAO' AS value,array_agg(e.id) AS ids
   FROM public.billing_import_entries e CROSS JOIN LATERAL billing_private.import_values_json(d.owner_id,e.id) vals
   WHERE e.owner_id=d.owner_id AND e.document_id=d.id AND e.id=ANY(moved_ids)
   GROUP BY 1
  LOOP
   plot_result=billing_private.save_import_plot_area(jsonb_build_object(
    'id',d.id,'entryIds',group_edit.ids,'value',group_edit.value,'expectedUpdatedAt',d.updated_at));
   IF plot_result->>'saved' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Há mais de um talhão com esse código. Confira o cadastro ou escolha o talhão na edição da célula.' USING ERRCODE='23514';
   END IF;
   SELECT * INTO d FROM public.billing_import_documents WHERE owner_id=d.owner_id AND id=d.id;
  END LOOP;
 END IF;

 IF changed_keys && equipment_keys AND fields @> '[{"key":"COD_EQUIPAMENTO_TRANSPORTE"},{"key":"COD_EQUIPAMENTO_COMPARTIMENTO"}]' THEN
  FOR group_edit IN
   SELECT vals->>'COD_EQUIPAMENTO_TRANSPORTE' AS value,array_agg(e.id) AS ids
   FROM public.billing_import_entries e CROSS JOIN LATERAL billing_private.import_values_json(d.owner_id,e.id) vals
   WHERE e.owner_id=d.owner_id AND e.document_id=d.id AND e.id=ANY(moved_ids)
   GROUP BY 1
  LOOP
   PERFORM billing_private.import_spread_equipment(d,group_edit.ids,group_edit.value);
  END LOOP;
 END IF;
 IF 'NR_ORDEM_COLHEITA'=ANY(changed_keys) THEN
  FOR group_edit IN
   WITH selected AS MATERIALIZED (
    SELECT e.id,v AS vals,
     billing_private.import_plot_code(v->>'COD_FAZENDA') AS farm,
     billing_private.import_plot_code(v->>'COD_TALHAO') AS plot
    FROM public.billing_import_entries e CROSS JOIN LATERAL billing_private.import_values_json(d.owner_id,e.id) v
    WHERE e.owner_id=d.owner_id AND e.document_id=d.id AND e.id=ANY(moved_ids)
   )
   SELECT DISTINCT ON (farm,plot,vals->>'NR_ORDEM_COLHEITA',CASE WHEN farm='' OR plot='' THEN id END) id,vals
   FROM selected ORDER BY farm,plot,vals->>'NR_ORDEM_COLHEITA',CASE WHEN farm='' OR plot='' THEN id END,id
  LOOP
   PERFORM billing_private.import_spread_harvest_order(d,group_edit.id,group_edit.vals);
  END LOOP;
 END IF;

 -- Reject incompatible group values or computed columns rather than silently
 -- erase the origin while the import rules replace the requested destination.
 IF EXISTS(
  SELECT 1 FROM public.billing_import_entries e
  CROSS JOIN LATERAL billing_private.import_values_json(d.owner_id,e.id) vals
  WHERE e.owner_id=d.owner_id AND e.document_id=d.id AND e.id=ANY(moved_ids)
   AND (coalesce(vals->>origin_key,'')<>'' OR vals->>target_key IS DISTINCT FROM expected_values->>e.id::text)
 ) THEN
  RAISE EXCEPTION 'As regras de preenchimento dessas colunas impedem o recorte. Nenhum valor foi movido.' USING ERRCODE='23514';
 END IF;

 UPDATE public.billing_import_entries SET reviewed=false
 WHERE owner_id=d.owner_id AND document_id=d.id AND id=ANY(moved_ids) AND reviewed;
 UPDATE public.billing_import_documents SET updated_at=clock_timestamp()
 WHERE owner_id=d.owner_id AND id=d.id;
 RETURN jsonb_build_object('movedCount',cardinality(moved_ids));
END $$;
REVOKE ALL ON FUNCTION billing_private.import_move_cells(public.billing_import_documents,jsonb) FROM PUBLIC,anon,authenticated;

DO $$
DECLARE
 definition text:=pg_get_functiondef('billing_private.import_documents_before_partner_destination_dispatch(text,jsonb)'::regprocedure);
 actions text:=$a$'append-source-entries','save-plot-area')$a$;
 route text:=$a$result=billing_private.import_documents_before_linked_edits_dispatch(p_action,p_payload);$a$;
BEGIN
 IF strpos(definition,actions)=0 OR strpos(definition,route)=0 THEN
  RAISE EXCEPTION 'Unexpected linked import edit dispatcher';
 END IF;
 definition=replace(definition,actions,$a$'append-source-entries','save-plot-area','move-cells')$a$);
 definition=replace(definition,route,$a$IF p_action='move-cells' THEN
  result=billing_private.import_move_cells(d,p_payload);
 ELSE
  result=billing_private.import_documents_before_linked_edits_dispatch(p_action,p_payload);
 END IF;$a$);
 EXECUTE definition;
END $$;

COMMIT;
