-- =====================================================================
-- Migración 04 · Caja única del negocio (la abre o cierra cualquiera;
-- todos venden en ella) y registro de quién la cerró.
-- =====================================================================
alter table public.cajas add column if not exists cerrada_por text;
alter table public.cajas add column if not exists cerrada_por_id uuid;

drop index if exists public.una_caja_abierta;
create unique index if not exists una_caja_abierta_global on public.cajas ((true)) where cierre is null;

create or replace function public._mi_caja() returns uuid
language plpgsql security definer set search_path = public as
$$ declare c uuid; begin
  select id into c from cajas where cierre is null order by apertura desc limit 1;
  if c is null then raise exception 'No hay una caja abierta. Abrila para empezar.'; end if;
  return c;
end $$;

create or replace function public.abrir_caja(monto bigint, detalle jsonb default null) returns uuid
language plpgsql security definer set search_path = public as
$$ declare c uuid; quien text; begin
  perform _req_activo();
  select usuario_nombre into quien from cajas where cierre is null limit 1;
  if found then raise exception 'La caja ya está abierta (la abrió %).', quien; end if;
  insert into cajas(usuario, usuario_nombre, monto_inicial, detalle_apertura)
  values (auth.uid(), mi_nombre(), greatest(coalesce(monto,0),0), detalle) returning id into c;
  return c;
end $$;

create or replace function public.resumen_caja(cid uuid) returns jsonb
language plpgsql stable security definer set search_path = public as
$$ declare c cajas; r jsonb; ef bigint; otros jsonb; cob bigint; cobotros bigint; dev bigint; begin
  perform _req_activo();
  select * into c from cajas where id = cid;
  if not found or (c.cierre is not null and not es_admin()) then raise exception 'Caja no encontrada'; end if;
  select coalesce(sum(total),0) into ef from ventas where caja_id = cid and not anulada and metodo = 'efectivo';
  select coalesce(jsonb_object_agg(metodo, t), '{}'::jsonb) into otros
    from (select metodo, sum(total) t from ventas where caja_id = cid and not anulada group by metodo) x;
  select coalesce(sum(monto),0) into cob from cuenta where caja_id = cid and tipo = 'pago' and metodo = 'efectivo';
  select coalesce(sum(monto),0) into cobotros from cuenta where caja_id = cid and tipo = 'pago' and metodo <> 'efectivo';
  select coalesce(sum(monto),0) into dev from garantias where devuelta_caja = cid and estado = 'devuelta';
  r := jsonb_build_object('inicial', c.monto_inicial, 'ventas_efectivo', ef, 'por_metodo', otros,
        'cobros_efectivo', cob, 'cobros_otros', cobotros, 'garantias_devueltas', dev,
        'esperado', c.monto_inicial + ef + cob - dev,
        'ventas', (select count(*) from ventas where caja_id = cid and not anulada));
  return r;
end $$;

create or replace function public.cerrar_caja(contado bigint, nota text, detalle jsonb default null) returns jsonb
language plpgsql security definer set search_path = public as
$$ declare cid uuid; esp bigint; r jsonb; begin
  perform _req_activo();
  cid := _mi_caja();
  r := resumen_caja(cid);
  esp := (r->>'esperado')::bigint;
  update cajas set cierre = now(), esperado = esp, contado = coalesce(cerrar_caja.contado,0),
    diferencia = coalesce(cerrar_caja.contado,0) - esp, nota = cerrar_caja.nota, detalle_cierre = cerrar_caja.detalle,
    cerrada_por = mi_nombre(), cerrada_por_id = auth.uid()
  where id = cid;
  return r || jsonb_build_object('contado', contado, 'diferencia', coalesce(contado,0) - esp);
end $$;

-- Todos ven la caja abierta; el historial de cajas cerradas es solo del administrador.
drop policy if exists p_sel on public.cajas;
create policy p_sel on public.cajas for select to authenticated using (es_admin() or (cierre is null and es_activo()));

revoke execute on all functions in schema public from anon, public;
grant execute on all functions in schema public to authenticated;
