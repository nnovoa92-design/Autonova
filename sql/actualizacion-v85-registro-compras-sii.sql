-- ============================================================
-- v85 — Compras cuadradas con el Registro de Compras del SII (vía Haulmer)
--
--  * El F29 usa el Registro de Compras del SII (documentos en estado «Registro», por período), no las facturas
--    recibidas por fecha de emisión. Se guarda el resumen mensual por estado (registro, pendiente, no incluir,
--    reclamado) desde GET /v2/dte/registry/purchase/{año}/{mes}.
--  * Cada noche se le pide a Haulmer que actualice su copia del RCV desde el SII (POST /v2/dte/registry/sync-rcv),
--    para el mes en curso y el anterior.
--  * Limpieza: compras importadas por XML que quedaron repetidas con las traídas de Haulmer (mismo tipo, folio y RUT
--    escrito distinto) se eliminan; queda la de Haulmer.
--
-- Requiere v84. Seguro de correr más de una vez.
-- ============================================================

create table if not exists haulmer_resumen_compras (
  periodo int not null,              -- YYYYMM (período del registro en el SII)
  estado text not null,              -- registro | pendiente | no_incluir | reclamado
  tipo_dte int not null,
  cantidad int not null default 0,
  neto numeric(14,2) not null default 0,
  iva numeric(14,2) not null default 0,
  exento numeric(14,2) not null default 0,
  total numeric(14,2) not null default 0,
  actualizado_en timestamptz not null default now(),
  primary key (periodo, estado, tipo_dte)
);
alter table haulmer_resumen_compras enable row level security;
drop policy if exists haulmer_resumen_compras_lectura on haulmer_resumen_compras;
create policy haulmer_resumen_compras_lectura on haulmer_resumen_compras for select using (es_autorizado());

alter table haulmer_sync add column if not exists rcv_mensaje text;

-- RUT normalizado (solo dígitos y K, sin ceros a la izquierda): para comparar «76.000.000-1» con «76000000-1»
create or replace function _rut_norm(p text) returns text language sql immutable as $$
  select ltrim(upper(regexp_replace(coalesce(p, ''), '[^0-9kK]', '', 'g')), '0');
$$;

-- Limpieza de duplicados XML vs Haulmer
delete from compras_dte x
 using compras_dte h
 where h.origen = 'haulmer' and coalesce(x.origen, 'xml') <> 'haulmer'
   and x.id <> h.id and x.tipo_dte = h.tipo_dte and x.folio = h.folio
   and _rut_norm(x.rut_emisor) = _rut_norm(h.rut_emisor);

-- Resumen del Registro de Compras de un mes (todos los estados)
create or replace function _haulmer_registro_compras(p_mes date) returns text
language plpgsql security definer set search_path = public as $$
declare v_j jsonb; e jsonb; r jsonb; v_estado text; v_per int := to_char(p_mes, 'YYYYMM')::int;
begin
  v_j := _haulmer_api('GET', '/v2/dte/registry/purchase/' || extract(year from p_mes)::int || '/' || extract(month from p_mes)::int, null);
  if v_j ? '_error' then return v_j ->> '_error'; end if;
  if jsonb_typeof(v_j) <> 'array' then return 'Respuesta inesperada del registro de compras'; end if;
  delete from haulmer_resumen_compras where periodo = v_per;
  for e in select * from jsonb_array_elements(v_j) loop
    v_estado := case lower(coalesce(e ->> 'estado', ''))
                  when 'registro' then 'registro' when 'registrado' then 'registro' when 'registered' then 'registro'
                  when 'pendiente' then 'pendiente' when 'pending' then 'pendiente'
                  when 'no_incluir' then 'no_incluir' when 'no incluir' then 'no_incluir' when 'exclude' then 'no_incluir'
                  when 'reclamado' then 'reclamado' when 'reclaimed' then 'reclamado'
                  else lower(coalesce(e ->> 'estado', 'otro')) end;
    for r in select * from jsonb_array_elements(coalesce(e -> 'registros', '[]'::jsonb)) loop
      insert into haulmer_resumen_compras (periodo, estado, tipo_dte, cantidad, neto, iva, exento, total)
      values (v_per, v_estado, (r ->> 'tipoDocumento')::int, coalesce((r ->> 'cantDocumentos')::int, 0),
              coalesce((r ->> 'totalMntNeto')::numeric, 0), coalesce((r ->> 'totalMntIVA')::numeric, 0),
              coalesce((r ->> 'totalMntExe')::numeric, 0), coalesce((r ->> 'totalMntTotal')::numeric, 0))
      on conflict (periodo, estado, tipo_dte) do update set
        cantidad = haulmer_resumen_compras.cantidad + excluded.cantidad, neto = haulmer_resumen_compras.neto + excluded.neto,
        iva = haulmer_resumen_compras.iva + excluded.iva, exento = haulmer_resumen_compras.exento + excluded.exento,
        total = haulmer_resumen_compras.total + excluded.total, actualizado_en = now();
    end loop;
  end loop;
  return null;
end $$;
revoke execute on function _haulmer_registro_compras(date) from public, anon, authenticated;

-- Pedirle a Haulmer que actualice su copia del RCV (ventas y compras) desde el SII. No espera el resultado.
create or replace function _haulmer_pedir_sync_rcv(p_mes date) returns text
language plpgsql security definer set search_path = public as $$
declare v_j jsonb; v_msg text := ''; v_reg text;
begin
  foreach v_reg in array array['purchase', 'sales'] loop
    perform pg_sleep(0.35);
    v_j := _haulmer_api('POST', '/v2/dte/registry/sync-rcv', jsonb_build_object('registro', v_reg, 'periodo', to_char(p_mes, 'YYYYMM')::int));
    v_msg := v_msg || case when v_j ? '_error' then v_reg || ': ' || (v_j ->> '_error') || '. ' else '' end;
  end loop;
  return nullif(v_msg, '');
end $$;
revoke execute on function _haulmer_pedir_sync_rcv(date) from public, anon, authenticated;

-- Envoltura: sincronización de documentos (v84) + registro de compras de cada mes del rango
create or replace function _haulmer_sincronizar_todo(p_desde date, p_hasta date, p_origen text, p_pedir_rcv boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_res jsonb; v_mes date; v_err text; v_rcv text; v_log bigint;
begin
  if p_pedir_rcv then
    v_mes := date_trunc('month', p_desde)::date;
    while v_mes <= p_hasta loop
      v_rcv := coalesce(v_rcv, '') || coalesce(_haulmer_pedir_sync_rcv(v_mes), '');
      v_mes := (v_mes + interval '1 month')::date;
    end loop;
  end if;
  v_res := _haulmer_sincronizar(p_desde, p_hasta, p_origen);
  if coalesce((v_res ->> 'ok')::boolean, false) then
    v_mes := date_trunc('month', p_desde)::date;
    while v_mes <= p_hasta loop
      perform pg_sleep(0.35);
      v_err := _haulmer_registro_compras(v_mes);
      exit when v_err is not null;
      v_mes := (v_mes + interval '1 month')::date;
    end loop;
  end if;
  select max(id) into v_log from haulmer_sync where origen = p_origen;
  update haulmer_sync set rcv_mensaje = nullif(concat_ws(' ', nullif(v_rcv, ''), case when v_err is not null then 'Registro de compras: ' || v_err end), '')
   where id = v_log;
  return v_res || jsonb_build_object('registro_compras_error', v_err, 'rcv_error', nullif(v_rcv, ''));
end $$;
revoke execute on function _haulmer_sincronizar_todo(date, date, text, boolean) from public, anon, authenticated;

-- Automática (cron 04:00): pide actualizar el RCV del mes y del anterior, y sincroniza
create or replace function haulmer_sincronizar_auto() returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_hoy date := (now() at time zone 'America/Santiago')::date;
begin
  if _haulmer_clave() is null then return jsonb_build_object('ok', false, 'error', 'sin clave'); end if;
  return _haulmer_sincronizar_todo(
    case when extract(day from v_hoy) <= 10 then (date_trunc('month', v_hoy) - interval '1 month')::date else date_trunc('month', v_hoy)::date end,
    v_hoy, 'auto', true);
end $$;
revoke execute on function haulmer_sincronizar_auto() from public, anon, authenticated;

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
  return _haulmer_sincronizar_todo(v_desde, v_hasta, 'manual', false);
end $$;
revoke execute on function haulmer_sincronizar_ahora(int, int) from public, anon;
grant execute on function haulmer_sincronizar_ahora(int, int) to authenticated;

create or replace function haulmer_sincronizar_mes(p_anio int, p_mes int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_desde date; v_hasta date; v_hoy date := (now() at time zone 'America/Santiago')::date;
begin
  if not es_admin() then return jsonb_build_object('ok', false, 'error', 'Solo el administrador puede traer el historial.'); end if;
  if p_anio < 2015 or p_mes not between 1 and 12 then return jsonb_build_object('ok', false, 'error', 'Mes inválido.'); end if;
  v_desde := make_date(p_anio, p_mes, 1);
  if v_desde > v_hoy then return jsonb_build_object('ok', true, 'documentos', 0, 'compras', 0); end if;
  v_hasta := least((v_desde + interval '1 month - 1 day')::date, v_hoy);
  return _haulmer_sincronizar_todo(v_desde, v_hasta, 'historial', false);
end $$;
revoke execute on function haulmer_sincronizar_mes(int, int) from public, anon;
grant execute on function haulmer_sincronizar_mes(int, int) to authenticated;

-- «Pedir al SII» desde Configuración: Haulmer actualiza su copia del RCV de un mes (luego se vuelve a sincronizar)
create or replace function haulmer_pedir_rcv(p_anio int, p_mes int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_msg text;
begin
  if not es_admin() then return jsonb_build_object('ok', false, 'error', 'Solo el administrador.'); end if;
  v_msg := _haulmer_pedir_sync_rcv(make_date(p_anio, p_mes, 1));
  return jsonb_build_object('ok', v_msg is null, 'error', v_msg);
end $$;
revoke execute on function haulmer_pedir_rcv(int, int) from public, anon;
grant execute on function haulmer_pedir_rcv(int, int) to authenticated;

-- Verificación: debe decir «ok»
select case when to_regclass('public.haulmer_resumen_compras') is not null
             and to_regprocedure('_haulmer_sincronizar_todo(date, date, text, boolean)') is not null
            then 'ok' else 'revisar' end as v85;
