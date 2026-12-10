-- ============================================================
-- v87 — Pie de correo sin repeticiones (igual que correoHtml en assets/js/layout.js)
--
--  * La despedida escrita («Saludos, / taller / dirección · teléfono») ya está en la imagen de firma:
--    en el diseño queda solo «Saludos,» y luego la imagen.
--  * Un solo pie compacto: «📅 Reservar otra hora» (solo si el correo no trae ya un link de reserva) e Instagram,
--    en una misma fila. Se quitan el bloque grande de Instagram y el bloque repetido de reserva.
--  * Abajo: nombre del taller, dirección y teléfono.
--  * Nuevo botón «📄 Ver el informe y descargar el PDF» para el link del informe al entregar el vehículo.
--
-- Requiere v79. Seguro de correr más de una vez.
-- ============================================================

create or replace function _boton_correo(p_url text) returns text language sql immutable as $$
  select '<table role="presentation" cellpadding="0" cellspacing="0" border="0" style="margin:4px 0 20px;"><tr><td style="border-radius:10px;background:#d4a84b;">'
      || '<a href="' || _esc_html(p_url) || '" target="_blank" style="display:inline-block;padding:13px 24px;font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:bold;color:#15181e;text-decoration:none;border-radius:10px;">'
      || case when p_url like '%#condiciones%' then '📋 Ver condiciones completas'
              when p_url like '%/encuesta.html%' then '⭐ Responder la encuesta (30 segundos)'
              when p_url like '%/inspeccion-ingreso.html%' then '✍️ Revisar y firmar la inspección'
              when p_url like '%/inspeccion.html%' then '📋 Ver el informe de inspección'
              when p_url like '%/cotizacion.html%' then '📄 Ver y aprobar la cotización'
              when p_url like '%/diagnostico.html%' then '🔎 Ver el informe de diagnóstico'
              when p_url like '%informe=1%' then '📄 Ver el informe y descargar el PDF'
              when p_url like '%/portal.html%' then '🚗 Seguir mi vehículo'
              when p_url like '%/mi-cita.html%' then '📅 Cambiar o cancelar mi hora'
              when p_url like '%/pago.html%convenio=1%' then '🤝 Proponer un convenio de pago'
              when p_url like '%/pago.html%' then '💳 Ver mi saldo y cómo pagar'
              when p_url like '%/reservar.html%' then '📅 Reservar hora'
              when p_url like '%/club.html%' then '🎁 Compartir mi código'
              else 'Abrir enlace' end
      || '</a></td></tr></table>'
$$;

create or replace function _correo_html(p_asunto text, p_texto text) returns text
language plpgsql stable security definer set search_path = public as $$
declare
  cfg taller_config%rowtype;
  v_app text; v_taller text; v_ig text; v_ig_usr text; v_tit text; v_previa text; v_texto text;
  v_partes text := ''; v_parrafo text := null; v_l text; m text[];
  v_contacto text; v_firma text; v_botones text := ''; v_pie text := '';
  c_p constant text := 'margin:0 0 16px;font-family:Arial,Helvetica,sans-serif;font-size:16px;line-height:1.6;color:#2b3038;';
  c_f constant text := 'font-family:Impact,''Arial Black'',Arial,Helvetica,sans-serif;';
  c_hr constant text := '<div style="height:2px;background:#d4a84b;margin:6px 0 20px;font-size:0;line-height:0;">&nbsp;</div>';
  c_b constant text := 'display:inline-block;text-decoration:none;font-family:Arial,Helvetica,sans-serif;font-weight:bold;font-size:14px;padding:12px 20px;border-radius:999px;margin:4px 4px;';
begin
  select * into cfg from taller_config where id = 1;
  v_app := rtrim(coalesce(nullif(btrim(cfg.app_url), ''), 'https://autonova.nnovoa92.workers.dev'), '/');
  v_taller := coalesce(nullif(btrim(cfg.nombre), ''), 'Autonova');
  v_ig := _club_instagram();
  v_ig_usr := case when v_ig is not null then '@' || replace(v_ig, 'https://instagram.com/', '') else '' end;
  v_tit := btrim(coalesce(p_asunto, ''));
  if right(lower(v_tit), length(v_taller)) = lower(v_taller) then
    v_tit := btrim(regexp_replace(left(v_tit, length(v_tit) - length(v_taller)), '\s*[·—-]\s*$', ''));
  end if;

  -- La despedida escrita ya va en la imagen de firma: queda solo «Saludos,»
  v_contacto := concat_ws(' · ', nullif(btrim(coalesce(cfg.direccion, '')), ''), nullif(btrim(coalesce(cfg.telefono, '')), ''));
  v_firma := E'Saludos,\n' || coalesce(nullif(btrim(cfg.nombre), ''), 'El taller') || case when v_contacto <> '' then E'\n' || v_contacto else '' end;
  v_texto := replace(coalesce(p_texto, ''), v_firma, 'Saludos,');

  for v_l in select btrim(x, E' \t\r') from regexp_split_to_table(v_texto, E'\n') with ordinality as t(x, n) order by n loop
    if v_l ~* 'instagram\.com' then continue; end if;      -- Instagram va en el pie
    if v_l = '' or v_l ~ '^━+$' or v_l ~ '^https?://\S+$' or v_l ~ '^(.*):\s*(https?://\S+)$' then
      m := case when v_l ~ '^https?://\S+$' or v_l = '' or v_l ~ '^━+$' then null else regexp_match(v_l, '^(.*):\s*(https?://\S+)$') end;
      if m is not null then v_parrafo := coalesce(v_parrafo || '<br>', '') || _linea_correo(m[1] || ':'); end if;
      if v_parrafo is not null then
        v_partes := v_partes || '<p style="' || c_p || '">' || v_parrafo || '</p>';
        v_parrafo := null;
      end if;
      if v_l ~ '^━+$' then v_partes := v_partes || c_hr;
      elsif v_l ~ '^https?://\S+$' then v_partes := v_partes || _boton_correo(v_l);
      elsif m is not null then v_partes := v_partes || _boton_correo(m[2]);
      end if;
      continue;
    end if;
    v_parrafo := coalesce(v_parrafo || '<br>', '') || _linea_correo(v_l);
  end loop;
  if v_parrafo is not null then v_partes := v_partes || '<p style="' || c_p || '">' || v_parrafo || '</p>'; end if;

  select left(btrim(x, E' \t\r'), 110) into v_previa
    from regexp_split_to_table(v_texto, E'\n') with ordinality as t(x, n)
   where btrim(x, E' \t\r') <> '' and btrim(x, E' \t\r') !~* '^hola\M' and x !~ 'https?:'
   order by n limit 1;

  -- Pie compacto: reserva (si el correo no la trae) + Instagram en una fila
  if position('/reservar.html' in v_texto) = 0 then
    v_botones := v_botones || '<a href="' || _esc_html(v_app) || '/reservar.html" target="_blank" style="' || c_b || 'background:#e1341e;color:#ffffff;">📅 Reservar otra hora</a>';
  end if;
  if v_ig is not null then
    v_botones := v_botones || '<a href="' || _esc_html(v_ig) || '" target="_blank" style="' || c_b || 'background:#d6249f;background-image:linear-gradient(45deg,#fdb045,#fd5949 40%,#d6249f 70%,#285aeb);color:#ffffff;">📸 ' || _esc_html(v_ig_usr) || '</a>';
  end if;
  if v_botones <> '' then
    v_pie := '<tr><td class="pad" align="center" style="padding:6px 36px 26px;">'
      || case when v_ig is not null then '<div style="font-family:Arial,Helvetica,sans-serif;font-size:13px;color:#6a727f;margin:0 0 8px;">Mecánica honesta, explicada para que entiendas qué se le hace a tu auto.</div>' else '' end
      || v_botones || '</td></tr>';
  end if;

  return '<!DOCTYPE html><html lang="es"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>' || _esc_html(v_tit) || '</title>'
    || '<style>@media (max-width:620px){.contenedor{width:100%!important}.pad{padding-left:20px!important;padding-right:20px!important}}</style></head>'
    || '<body style="margin:0;padding:0;background:#eceef2;">'
    || '<div style="display:none;max-height:0;overflow:hidden;opacity:0;color:transparent;">' || _esc_html(coalesce(v_previa, '')) || '</div>'
    || '<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="background:#eceef2;"><tr><td align="center" style="padding:24px 10px;">'
    || '<table role="presentation" class="contenedor" width="600" cellpadding="0" cellspacing="0" border="0" style="width:600px;max-width:600px;background:#ffffff;border-radius:16px;overflow:hidden;">'
    || '<tr><td align="center" style="background:#0d0e11;padding:22px 20px 16px;"><a href="' || _esc_html(v_app) || '/reservar.html" target="_blank"><img src="' || _esc_html(v_app) || '/assets/img/logo-correo.jpg" width="200" alt="' || _esc_html(v_taller) || '" style="display:block;width:200px;max-width:70%;height:auto;border:0;"></a></td></tr>'
    || '<tr><td style="height:5px;background:#e1341e;background-image:linear-gradient(90deg,#e1341e,#d4a84b);font-size:0;line-height:0;">&nbsp;</td></tr>'
    || '<tr><td class="pad" style="padding:30px 36px 6px;">'
    || '<h1 style="margin:0 0 20px;' || c_f || 'font-weight:normal;font-size:26px;line-height:1.2;letter-spacing:0.5px;text-transform:uppercase;color:#0d0e11;">' || _esc_html(v_tit) || '</h1>'
    || v_partes
    || '</td></tr>'
    || '<tr><td class="pad" style="padding:4px 36px 14px;"><div style="border-top:1px solid #e3e6eb;padding-top:16px;"><img src="' || _esc_html(v_app) || '/assets/img/firma-correo.jpg" width="420" alt="Firma ' || _esc_html(v_taller) || '" style="display:block;width:420px;max-width:100%;height:auto;border:0;"></div></td></tr>'
    || v_pie
    || '<tr><td style="background:#f4f5f7;padding:16px 36px;font-family:Arial,Helvetica,sans-serif;font-size:12px;line-height:1.6;color:#6a727f;text-align:center;">'
    || '<strong style="color:#15181e;">' || _esc_html(v_taller) || '</strong>'
    || case when v_contacto <> '' then '<br>' || _esc_html(v_contacto) else '' end
    || '<br>Recibes este correo por un servicio o una reserva en ' || _esc_html(v_taller) || '.'
    || '</td></tr></table></td></tr></table></body></html>';
end $$;
revoke execute on function _correo_html(text, text) from public, anon, authenticated;

-- Comprobación: debe decir «ok»
select case when _correo_html('Prueba', E'Hola\n\nSaludos,\nAutonova') like '%firma-correo.jpg%'
             and _correo_html('Prueba', 'Hola') not like '%Síguenos en Instagram%'
            then 'ok' else 'revisar' end as v87;
