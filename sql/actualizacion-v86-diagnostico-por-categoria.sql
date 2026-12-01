-- ============================================================
-- v86 — El informe del diagnóstico (link del cliente) con los trabajos agrupados por categoría
--
--  * portal_consultar_diagnostico: igual que v56 + la categoría de cada línea y su orden
--    (la de la línea, o la de su trabajo del catálogo). La línea del cobro del diagnóstico va primero.
--  * Se completa la categoría de las líneas de diagnósticos ya existentes que vienen de un trabajo.
--
-- Requiere v82. Seguro de correr más de una vez.
-- ============================================================

update diagnostico_items i set categoria_id = t.categoria_id from trabajos t
 where i.trabajo_id = t.id and i.categoria_id is null and t.categoria_id is not null;

create or replace function portal_consultar_diagnostico(p_id uuid)
returns jsonb
language sql
security definer
set search_path = public
as $$
  with d as (
    select * from diagnosticos where id = p_id
  ),
  c as (
    select c.* from cotizaciones c join d on c.id = d.cotizacion_id
  ),
  o as (
    select o.* from ordenes o join c on o.cotizacion_id = c.id
    order by o.creado_en asc limit 1
  )
  select jsonb_build_object(
    'numero', d.numero,
    'fecha', d.fecha,
    'km', d.km,
    'motivo', d.motivo,
    'hallazgos', d.hallazgos,
    'conclusion', d.conclusion,
    'respuesta', d.respuesta,
    'respuesta_fecha', d.respuesta_fecha,
    'inspeccion', case when jsonb_array_length(d.checklist_recepcion) > 0 then jsonb_build_object(
        'items', jsonb_array_length(d.checklist_recepcion),
        'firmada', d.checklist_firma_png is not null,
        'firma_fecha', d.checklist_firma_fecha
      ) else null end,
    'diagnostico', jsonb_build_object(
      'horas', d.horas_diagnostico,
      'valor_hora', d.valor_hora_diagnostico,
      'monto', d.horas_diagnostico * d.valor_hora_diagnostico
    ),
    'descuento_tipo', coalesce(o.descuento_tipo, c.descuento_tipo, d.descuento_tipo),
    'descuento_pct', coalesce(o.descuento_pct, c.descuento_pct, d.descuento_pct),
    'descuento_monto', coalesce(o.descuento_monto, c.descuento_monto, d.descuento_monto),
    'descuento_base', coalesce(o.descuento_base, c.descuento_base, d.descuento_base),
    'con_iva', coalesce(o.con_iva, c.con_iva, d.con_iva),
    'cliente', jsonb_build_object('nombre', cl.nombre),
    'vehiculo', case when v.id is null then null
      else jsonb_build_object('patente', v.patente, 'marca', v.marca, 'modelo', v.modelo, 'anio', v.anio) end,
    'taller', (
      select jsonb_build_object(
        'nombre', nombre, 'telefono', telefono,
        'direccion', direccion, 'iva_pct', iva_pct,
        'politica_inspeccion_texto', politica_inspeccion_texto,
        'politicas_generales_texto', politicas_generales_texto
      ) from taller_config where id = 1
    ),
    'cotizacion', case when c.id is null then null
      else jsonb_build_object('id', c.id, 'numero', c.numero, 'estado', c.estado) end,
    'orden', case when o.id is null then null
      else jsonb_build_object('numero', o.numero, 'estado', o.estado) end,
    'items', case
      when o.id is not null then (
        select coalesce(jsonb_agg(jsonb_build_object(
          'descripcion', oi.descripcion, 'cantidad', oi.cantidad,
          'precio_unitario', oi.precio_unitario, 'tipo', oi.tipo, 'tipo_otro', oi.tipo_otro,
          'horas', oi.horas, 'por_hora', oi.por_hora, 'trabajo_id', oi.trabajo_id,
          'categoria', ct.nombre, 'categoria_orden', ct.orden
        ) order by oi.orden), '[]'::jsonb)
        from orden_items oi
        left join trabajos tr on tr.id = oi.trabajo_id
        left join categorias_trabajos ct on ct.id = coalesce(oi.categoria_id, tr.categoria_id)
        where oi.orden_id = o.id
      )
      when c.id is not null then (
        select coalesce(jsonb_agg(jsonb_build_object(
          'descripcion', ci.descripcion, 'cantidad', ci.cantidad,
          'precio_unitario', ci.precio_unitario, 'tipo', ci.tipo, 'tipo_otro', ci.tipo_otro,
          'horas', ci.horas, 'por_hora', ci.por_hora, 'trabajo_id', ci.trabajo_id,
          'categoria', ct.nombre, 'categoria_orden', ct.orden
        ) order by ci.orden), '[]'::jsonb)
        from cotizacion_items ci
        left join trabajos tr on tr.id = ci.trabajo_id
        left join categorias_trabajos ct on ct.id = coalesce(ci.categoria_id, tr.categoria_id)
        where ci.cotizacion_id = c.id
      )
      else (
        -- Sin cotización/OT: el diagnóstico (horas x valor hora) va primero, luego los trabajos recomendados
        select coalesce(jsonb_agg(q.linea order by q.ord, q.sub), '[]'::jsonb)
        from (
          select 0 as ord, 0 as sub, jsonb_build_object(
            'descripcion', 'Diagnóstico', 'cantidad', d.horas_diagnostico,
            'precio_unitario', d.valor_hora_diagnostico, 'tipo', 'mano_obra', 'tipo_otro', null,
            'horas', d.horas_diagnostico, 'por_hora', true,
            'es_diagnostico', true
          ) as linea
          where d.horas_diagnostico > 0 and d.valor_hora_diagnostico > 0
          union all
          select 1, di.orden, jsonb_build_object(
            'descripcion', di.descripcion, 'cantidad', di.cantidad,
            'precio_unitario', di.precio_unitario, 'tipo', di.tipo, 'tipo_otro', di.tipo_otro,
            'horas', di.horas, 'por_hora', di.por_hora, 'trabajo_id', di.trabajo_id,
            'categoria', ct.nombre, 'categoria_orden', ct.orden
          )
          from diagnostico_items di
          left join trabajos tr on tr.id = di.trabajo_id
          left join categorias_trabajos ct on ct.id = coalesce(di.categoria_id, tr.categoria_id)
          where di.diagnostico_id = d.id
        ) q
      )
    end
  )
  from d
  join clientes cl on cl.id = d.cliente_id
  left join vehiculos v on v.id = d.vehiculo_id
  left join c on true
  left join o on true;
$$;
grant execute on function portal_consultar_diagnostico(uuid) to anon;

-- Verificación: debe decir «ok»
select case when to_regprocedure('portal_consultar_diagnostico(uuid)') is not null then 'ok' else 'revisar' end as v86;
