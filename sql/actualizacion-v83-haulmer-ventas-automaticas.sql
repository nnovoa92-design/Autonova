-- ============================================================
-- v83 — Boletas y facturas automáticas desde Haulmer (API OpenFactura) + Ingresos vs facturado
--
--  * La API key de Haulmer se guarda cifrada en Supabase Vault (Contabilidad → «Conexión con Haulmer»).
--    Nadie la puede leer de vuelta: solo la usa la sincronización.
--  * Cada madrugada (y con «Sincronizar ahora») se traen los documentos emitidos del mes
--    (POST /v2/dte/document/issued, 30 por página) a ventas_dte, sin duplicar con los XML importados,
--    y el resumen mensual del registro de ventas (GET /v2/dte/registry/sales/{año}/{mes}) para comparar.
--  * ventas_dte.orden_id vincula cada boleta/factura con su OT (panel «Ingresos vs facturado»).
--
-- Requiere las extensiones http y pg_cron (ya activas desde v64) y Supabase Vault (viene activo).
-- Seguro de correr más de una vez.
-- ============================================================

alter table ventas_dte add column if not exists origen text;            -- 'xml' (importado) | 'haulmer' (API)
alter table ventas_dte add column if not exists forma_pago text;
alter table ventas_dte add column if not exists token_haulmer text;
alter table ventas_dte add column if not exists orden_id uuid references ordenes(id) on delete set null;
alter table ventas_dte add column if not exists vinculo text;           -- 'auto' | 'manual' | 'ninguna' (no corresponde a una OT)
alter table ventas_dte add column if not exists actualizado_en timestamptz;
create index if not exists idx_ventas_dte_orden on ventas_dte (orden_id);

-- Resumen mensual del registro de ventas según Haulmer (por tipo de documento)
create table if not exists haulmer_resumen (
  periodo int not null,              -- YYYYMM
  tipo_dte int not null,
  cantidad int not null default 0,
  neto numeric(14,2) not null default 0,
  iva numeric(14,2) not null default 0,
  exento numeric(14,2) not null default 0,
  total numeric(14,2) not null default 0,
  actualizado_en timestamptz not null default now(),
  primary key (periodo, tipo_dte)
);
alter table haulmer_resumen enable row level security;
drop policy if exists haulmer_resumen_lectura on haulmer_resumen;
create policy haulmer_resumen_lectura on haulmer_resumen for select using (es_autorizado());

-- Historial de sincronizaciones (para ver si funciona y por qué falló)
create table if not exists haulmer_sync (
  id bigserial primary key,
  inicio timestamptz not null default now(),
  fin timestamptz,
  origen text not null default 'auto',     -- 'auto' (madrugada) | 'manual'
  desde date, hasta date,
  documentos int not null default 0,
  estado text not null default 'en_curso', -- en_curso | ok | error
  mensaje text
);
alter table haulmer_sync enable row level security;
drop policy if exists haulmer_sync_lectura on haulmer_sync;
create policy haulmer_sync_lectura on haulmer_sync for select using (es_autorizado());

-- ---------- La API key (Vault) ----------
create or replace function _haulmer_clave() returns text
language sql stable security definer set search_path = public as $$
  select nullif(decrypted_secret, '') from vault.decrypted_secrets where name = 'haulmer_api_key' limit 1;
$$;
revoke execute on function _haulmer_clave() from public, anon, authenticated;

-- Guardar o cambiar la clave (solo el administrador). Vacío = desconectar.
create or replace function haulmer_guardar_clave(p_clave text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_clave text := btrim(coalesce(p_clave, ''));
begin
  if not es_admin() then return jsonb_build_object('ok', false, 'error', 'Solo el administrador puede conectar Haulmer.'); end if;
  select id into v_id from vault.secrets where name = 'haulmer_api_key';
  if v_clave = '' then   -- desconectar: la clave queda vacía
    if v_id is not null then perform vault.update_secret(v_id, ''); end if;
    return jsonb_build_object('ok', true, 'conectado', false);
  end if;
  if length(v_clave) < 16 or v_clave ~ '\s' then return jsonb_build_object('ok', false, 'error', 'La API key no se ve bien copiada.'); end if;
  if v_id is null then perform vault.create_secret(v_clave, 'haulmer_api_key', 'API key de Haulmer (OpenFactura)');
  else perform vault.update_secret(v_id, v_clave); end if;
  return jsonb_build_object('ok', true, 'conectado', true);
end $$;
revoke execute on function haulmer_guardar_clave(text) from public, anon;
grant execute on function haulmer_guardar_clave(text) to authenticated;

-- Estado para la pantalla (sin mostrar la clave)
create or replace function haulmer_estado() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'conectado', _haulmer_clave() is not null,
    'ultima', (select to_jsonb(s) from haulmer_sync s order by id desc limit 1),
    'ultima_ok', (select max(fin) from haulmer_sync where estado = 'ok'))
  where es_autorizado();
$$;
revoke execute on function haulmer_estado() from public, anon;
grant execute on function haulmer_estado() to authenticated;

-- ---------- Llamada a la API ----------
create or replace function _haulmer_api(p_metodo text, p_ruta text, p_cuerpo jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_resp extensions.http_response; v_j jsonb; v_clave text := _haulmer_clave();
begin
  if v_clave is null then return jsonb_build_object('_error', 'Falta conectar Haulmer (API key).'); end if;
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT', '20');
  v_resp := extensions.http((
    p_metodo, 'https://api.haulmer.com' || p_ruta,
    array[extensions.http_header('apikey', v_clave)],
    'application/json',
    case when p_cuerpo is null then null else p_cuerpo::text end
  )::extensions.http_request);
  begin v_j := v_resp.content::jsonb; exception when others then v_j := null; end;
  if v_resp.status between 200 and 299 then return coalesce(v_j, '{}'::jsonb); end if;
  return jsonb_build_object('_error',
    case v_resp.status
      when 401 then 'Haulmer rechazó la API key (401). Revísala o genera una nueva.'
      when 429 then 'Haulmer pidió esperar (límite de consultas). Se reintenta en la próxima sincronización.'
      else 'Haulmer respondió HTTP ' || v_resp.status || coalesce(': ' || left(coalesce(v_j ->> 'message', v_j -> 'error' ->> 'message', v_resp.content), 300), '')
    end, '_status', v_resp.status);
end $$;
revoke execute on function _haulmer_api(text, text, jsonb) from public, anon, authenticated;

-- ---------- Sincronizar un rango de fechas ----------
create or replace function _haulmer_sincronizar(p_desde date, p_hasta date, p_origen text default 'auto') returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_log bigint; v_page int := 1; v_last int := 1; v_j jsonb; d jsonb; v_n int := 0; v_err text;
  v_mes date;
begin
  insert into haulmer_sync (origen, desde, hasta) values (p_origen, p_desde, p_hasta) returning id into v_log;

  -- 1) Documentos emitidos (todas las páginas)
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
    perform pg_sleep(0.4);   -- Haulmer permite 3 consultas por segundo
  end loop;

  -- 2) Resumen mensual del registro de ventas (para comparar), mes a mes
  if v_err is null then
    v_mes := date_trunc('month', p_desde)::date;
    while v_mes <= p_hasta loop
      perform pg_sleep(0.4);
      v_j := _haulmer_api('GET', '/v2/dte/registry/sales/' || extract(year from v_mes)::int || '/' || extract(month from v_mes)::int, null);
      if v_j ? '_error' then exit; end if;   -- el resumen es opcional: si falla, quedan igual los documentos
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

  update haulmer_sync set fin = now(), documentos = v_n,
         estado = case when v_err is null then 'ok' else 'error' end, mensaje = v_err
   where id = v_log;
  return jsonb_build_object('ok', v_err is null, 'documentos', v_n, 'error', v_err);
exception when others then
  update haulmer_sync set fin = now(), documentos = v_n, estado = 'error', mensaje = sqlerrm where id = v_log;
  return jsonb_build_object('ok', false, 'documentos', v_n, 'error', sqlerrm);
end $$;
revoke execute on function _haulmer_sincronizar(date, date, text) from public, anon, authenticated;

-- Automática (cron): el mes en curso; los primeros 10 días también el mes anterior
create or replace function haulmer_sincronizar_auto() returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_hoy date := (now() at time zone 'America/Santiago')::date;
begin
  if _haulmer_clave() is null then return jsonb_build_object('ok', false, 'error', 'sin clave'); end if;
  return _haulmer_sincronizar(
    case when extract(day from v_hoy) <= 10 then (date_trunc('month', v_hoy) - interval '1 month')::date else date_trunc('month', v_hoy)::date end,
    v_hoy, 'auto');
end $$;
revoke execute on function haulmer_sincronizar_auto() from public, anon, authenticated;

-- «Sincronizar ahora» desde Contabilidad (un mes; máximo una vez por minuto)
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

-- ---------- Programación: todos los días a las 04:00 de Chile (07:00 UTC) ----------
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'autonova-haulmer';
  perform cron.schedule('autonova-haulmer', '0 7 * * *', 'select public.haulmer_sincronizar_auto()');
exception when others then
  raise notice 'No se pudo programar la sincronización: %', sqlerrm;
end $$;

-- Verificación: debe decir «ok»
select case when exists (select 1 from information_schema.columns where table_name = 'ventas_dte' and column_name = 'orden_id')
             and to_regclass('public.haulmer_sync') is not null
             and exists (select 1 from cron.job where jobname = 'autonova-haulmer')
             and exists (select 1 from pg_extension where extname = 'http')
            then 'ok' else 'revisar' end as v83;
