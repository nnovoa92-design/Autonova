-- ============================================================
-- v84 — Contabilidad automática: compras desde Haulmer, historial y F29 estimado
--
--  * La sincronización con Haulmer ahora trae también los documentos RECIBIDOS (facturas de proveedores)
--    a compras_dte: con eso se calcula el IVA crédito sin importar XML.
--  * «Traer historial» (Configuración → Contabilidad): sincroniza mes a mes hacia atrás (ventas y compras).
--  * taller_config.contabilidad: { ppm_pct, remanente_inicial, remanente_periodo } para el F29 estimado.
--
-- Requiere v83. Seguro de correr más de una vez.
-- ============================================================

alter table compras_dte add column if not exists origen text;          -- 'xml' | 'haulmer'
alter table compras_dte add column if not exists forma_pago text;
alter table compras_dte add column if not exists fecha_recepcion date;
alter table compras_dte add column if not exists actualizado_en timestamptz;

alter table taller_config add column if not exists contabilidad jsonb not null default '{}'::jsonb;

-- Sincronizar un rango: emitidos → ventas_dte, recibidos → compras_dte, y resumen mensual de ventas
create or replace function _haulmer_sincronizar(p_desde date, p_hasta date, p_origen text default 'auto') returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_log bigint; v_page int; v_last int; v_j jsonb; d jsonb; v_n int := 0; v_c int := 0; v_err text; v_err_c text;
  v_mes date;
begin
  insert into haulmer_sync (origen, desde, hasta) values (p_origen, p_desde, p_hasta) returning id into v_log;

  -- 1) Documentos emitidos (ventas)
  v_page := 1;
  loop
    v_j := _haulmer_api('POST', '/v2/dte/document/issued',
             jsonb_build_object('Page', v_page::text, 'FchEmis', jsonb_build_object('gte', p_desde::text, 'lte', p_hasta::text)));
    if v_j ? '_error' then v_err := v_j ->> '_error'; exit; end if;
    for d in select * from jsonb_array_elements(coalesce(v_j -> 'data', '[]'::jsonb)) loop
      if coalesce((d ->> 'TipoDTE')::int, 0) = 0 or coalesce((d ->> 'Folio')::bigint, 0) = 0 then continue; end if;
      insert into ventas_dte (tipo_dte, folio, fecha, rut_receptor, receptor, neto, iva, exento, total,
                              origen, forma_pago, token_haulmer, actualizado_en)
      values ((d ->> 'TipoDTE')::int, (d ->> 'Folio')::bigint, left(d ->> 'FchEmis', 10)::date,
              nullif(concat_ws('-', d ->> 'RUTRecep', d ->> 'DV'), ''), nullif(btrim(coalesce(d ->> 'RznSocRecep', '')), ''),
              coalesce((d ->> 'MntNeto')::numeric, 0), coalesce((d ->> 'IVA')::numeric, 0),
              coalesce((d ->> 'MntExe')::numeric, 0), coalesce((d ->> 'MntTotal')::numeric, 0),
              'haulmer', d ->> 'FmaPago', d ->> 'token', now())
      on conflict (tipo_dte, folio) do update set
        fecha = excluded.fecha, rut_receptor = coalesce(excluded.rut_receptor, ventas_dte.rut_receptor),
        receptor = coalesce(excluded.receptor, ventas_dte.receptor),
        neto = excluded.neto, iva = excluded.iva, exento = excluded.exento, total = excluded.total,
        origen = coalesce(ventas_dte.origen, 'haulmer'), forma_pago = excluded.forma_pago,
        token_haulmer = excluded.token_haulmer, actualizado_en = now();
      v_n := v_n + 1;
    end loop;
    v_last := coalesce((v_j ->> 'last_page')::int, 1);
    exit when v_page >= v_last or v_page >= 60;
    v_page := v_page + 1;
    perform pg_sleep(0.35);   -- Haulmer permite 3 consultas por segundo
  end loop;

  -- 2) Documentos recibidos (compras a proveedores)
  if v_err is null then
    v_page := 1;
    loop
      perform pg_sleep(0.35);
      v_j := _haulmer_api('POST', '/v2/dte/document/received',
               jsonb_build_object('Page', v_page::text, 'FchEmis', jsonb_build_object('gte', p_desde::text, 'lte', p_hasta::text)));
      if v_j ? '_error' then v_err_c := v_j ->> '_error'; exit; end if;
      for d in select * from jsonb_array_elements(coalesce(v_j -> 'data', '[]'::jsonb)) loop
        if coalesce((d ->> 'TipoDTE')::int, 0) = 0 or coalesce((d ->> 'Folio')::bigint, 0) = 0 then continue; end if;
        insert into compras_dte (tipo_dte, folio, fecha, rut_emisor, emisor, neto, iva, exento, total,
                                 origen, forma_pago, fecha_recepcion, actualizado_en)
        values ((d ->> 'TipoDTE')::int, (d ->> 'Folio')::bigint, left(d ->> 'FchEmis', 10)::date,
                nullif(concat_ws('-', d ->> 'RUTEmisor', d ->> 'DV'), ''), nullif(btrim(coalesce(d ->> 'RznSoc', '')), ''),
                coalesce((d ->> 'MntNeto')::numeric, 0), coalesce((d ->> 'IVA')::numeric, 0),
                coalesce((d ->> 'MntExe')::numeric, 0), coalesce((d ->> 'MntTotal')::numeric, 0),
                'haulmer', d ->> 'FmaPago', nullif(left(coalesce(d ->> 'FchRecepSII', d ->> 'FchRecepOF', ''), 10), '')::date, now())
        on conflict (tipo_dte, folio, rut_emisor) do update set
          fecha = excluded.fecha, emisor = coalesce(excluded.emisor, compras_dte.emisor),
          neto = excluded.neto, iva = excluded.iva, exento = excluded.exento, total = excluded.total,
          origen = coalesce(compras_dte.origen, 'haulmer'), forma_pago = excluded.forma_pago,
          fecha_recepcion = coalesce(excluded.fecha_recepcion, compras_dte.fecha_recepcion), actualizado_en = now();
        v_c := v_c + 1;
      end loop;
      v_last := coalesce((v_j ->> 'last_page')::int, 1);
      exit when v_page >= v_last or v_page >= 60;
      v_page := v_page + 1;
    end loop;
  end if;

  -- 3) Resumen mensual del registro de ventas (para comparar), mes a mes
  if v_err is null then
    v_mes := date_trunc('month', p_desde)::date;
    while v_mes <= p_hasta loop
      perform pg_sleep(0.35);
      v_j := _haulmer_api('GET', '/v2/dte/registry/sales/' || extract(year from v_mes)::int || '/' || extract(month from v_mes)::int, null);
      if v_j ? '_error' then exit; end if;
      delete from haulmer_resumen where periodo = to_char(v_mes, 'YYYYMM')::int;
      insert into haulmer_resumen (periodo, tipo_dte, cantidad, neto, iva, exento, total)
      select to_char(v_mes, 'YYYYMM')::int, (r ->> 'tipoDocumento')::int, coalesce((r ->> 'cantDocumentos')::int, 0),
             coalesce((r ->> 'totalMntNeto')::numeric, 0), coalesce((r ->> 'totalMntIVA')::numeric, 0),
             coalesce((r ->> 'totalMntExe')::numeric, 0), coalesce((r ->> 'totalMntTotal')::numeric, 0)
        from jsonb_array_elements(coalesce(v_j -> 'registros', '[]'::jsonb)) r
       where (r ->> 'tipoDocumento') is not null
      on conflict (periodo, tipo_dte) do nothing;
      v_mes := (v_mes + interval '1 month')::date;
    end loop;
  end if;

  update haulmer_sync set fin = now(), documentos = v_n + v_c,
         estado = case when v_err is null then 'ok' else 'error' end,
         mensaje = coalesce(v_err, case when v_err_c is not null then 'Compras: ' || v_err_c end)
   where id = v_log;
  return jsonb_build_object('ok', v_err is null, 'documentos', v_n, 'compras', v_c, 'error', v_err, 'error_compras', v_err_c);
exception when others then
  update haulmer_sync set fin = now(), documentos = v_n + v_c, estado = 'error', mensaje = sqlerrm where id = v_log;
  return jsonb_build_object('ok', false, 'documentos', v_n, 'compras', v_c, 'error', sqlerrm);
end $$;
revoke execute on function _haulmer_sincronizar(date, date, text) from public, anon, authenticated;

-- «Sincronizar ahora» (Contabilidad): ahora devuelve también las compras
create or replace function haulmer_sincronizar_ahora(p_anio int, p_mes int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_desde date; v_hasta date; v_hoy date := (now() at time zone 'America/Santiago')::date;
begin
  if not es_autorizado() then return jsonb_build_object('ok', false, 'error', 'Sin permiso.'); end if;
  if exists (select 1 from haulmer_sync where origen = 'manual' and inicio > now() - interval '1 minute') then
    return jsonb_build_object('ok', false, 'error', 'Se acaba de sincronizar. Espera un minuto.');
  end if;
  v_desde := make_date(p_anio, p_mes, 1);
  v_hasta := least((v_desde + interval '1 month - 1 day')::date, v_hoy);
  if v_desde > v_hoy then return jsonb_build_object('ok', false, 'error', 'Ese mes aún no empieza.'); end if;
  return _haulmer_sincronizar(v_desde, v_hasta, 'manual');
end $$;
revoke execute on function haulmer_sincronizar_ahora(int, int) from public, anon;
grant execute on function haulmer_sincronizar_ahora(int, int) to authenticated;

-- «Traer historial» (Configuración → Contabilidad): un mes por llamada, solo el administrador
create or replace function haulmer_sincronizar_mes(p_anio int, p_mes int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_desde date; v_hasta date; v_hoy date := (now() at time zone 'America/Santiago')::date;
begin
  if not es_admin() then return jsonb_build_object('ok', false, 'error', 'Solo el administrador puede traer el historial.'); end if;
  if p_anio < 2015 or p_mes not between 1 and 12 then return jsonb_build_object('ok', false, 'error', 'Mes inválido.'); end if;
  v_desde := make_date(p_anio, p_mes, 1);
  if v_desde > v_hoy then return jsonb_build_object('ok', true, 'documentos', 0, 'compras', 0); end if;
  v_hasta := least((v_desde + interval '1 month - 1 day')::date, v_hoy);
  return _haulmer_sincronizar(v_desde, v_hasta, 'historial');
end $$;
revoke execute on function haulmer_sincronizar_mes(int, int) from public, anon;
grant execute on function haulmer_sincronizar_mes(int, int) to authenticated;

-- Verificación: debe decir «ok»
select case when exists (select 1 from information_schema.columns where table_name = 'compras_dte' and column_name = 'origen')
             and exists (select 1 from information_schema.columns where table_name = 'taller_config' and column_name = 'contabilidad')
             and to_regprocedure('haulmer_sincronizar_mes(int, int)') is not null
            then 'ok' else 'revisar' end as v84;
