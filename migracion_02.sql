-- =====================================================================
-- Migración 02 · Arqueo de billetes y monedas + carga de stock por factura
-- =====================================================================

-- ---------- Arqueo de caja ----------
alter table public.cajas add column if not exists detalle_apertura jsonb;
alter table public.cajas add column if not exists detalle_cierre jsonb;

drop function if exists public.abrir_caja(bigint);
create or replace function public.abrir_caja(monto bigint, detalle jsonb default null) returns uuid
language plpgsql security definer set search_path = public as
$$ declare c uuid; begin
  perform _req_activo();
  if exists (select 1 from cajas where usuario = auth.uid() and cierre is null) then raise exception 'Ya tenés una caja abierta'; end if;
  insert into cajas(usuario, usuario_nombre, monto_inicial, detalle_apertura)
  values (auth.uid(), mi_nombre(), greatest(coalesce(monto,0),0), detalle) returning id into c;
  return c;
end $$;

drop function if exists public.cerrar_caja(bigint, text);
create or replace function public.cerrar_caja(contado bigint, nota text, detalle jsonb default null) returns jsonb
language plpgsql security definer set search_path = public as
$$ declare cid uuid; esp bigint; r jsonb; begin
  perform _req_activo();
  cid := _mi_caja();
  r := resumen_caja(cid);
  esp := (r->>'esperado')::bigint;
  update cajas set cierre = now(), esperado = esp, contado = coalesce(cerrar_caja.contado,0),
    diferencia = coalesce(cerrar_caja.contado,0) - esp, nota = cerrar_caja.nota, detalle_cierre = cerrar_caja.detalle
  where id = cid;
  return r || jsonb_build_object('contado', contado, 'diferencia', coalesce(contado,0) - esp);
end $$;

-- ---------- Facturas de compra ----------
create table if not exists public.facturas(
  id uuid primary key default gen_random_uuid(),
  fecha timestamptz not null default now(),
  usuario uuid, usuario_nombre text,
  proveedor text, numero text, fecha_factura date,
  total bigint,
  foto text,
  items jsonb not null default '[]'::jsonb
);
alter table public.facturas enable row level security;
drop policy if exists p_sel on public.facturas;
create policy p_sel on public.facturas for select to authenticated using (es_activo());
grant select on public.facturas to authenticated;

create or replace function public.reponer_factura(d jsonb) returns uuid
language plpgsql security definer set search_path = public as
$$ declare fid uuid; it jsonb; p productos; q int; c bigint; ref text; v_items jsonb := '[]'::jsonb; begin
  perform _req_activo();
  if jsonb_array_length(coalesce(d->'items','[]'::jsonb)) = 0 then raise exception 'La factura no tiene productos para cargar'; end if;
  ref := 'Factura' || coalesce(' ' || nullif(trim(d->>'numero'),''), '') || coalesce(' · ' || nullif(trim(d->>'proveedor'),''), '');
  insert into facturas(usuario, usuario_nombre, proveedor, numero, fecha_factura, total, foto)
  values (auth.uid(), mi_nombre(), nullif(trim(d->>'proveedor'),''), nullif(trim(d->>'numero'),''),
          nullif(d->>'fecha_factura','')::date, nullif(d->>'total','')::bigint, nullif(d->>'foto',''))
  returning id into fid;
  for it in select * from jsonb_array_elements(d->'items') loop
    q := (it->>'cant')::int;
    if q is null or q < 1 then continue; end if;
    update productos set stock = stock + q where id = (it->>'pid')::uuid and activo returning * into p;
    if not found then raise exception 'Producto no encontrado en la factura'; end if;
    c := nullif(it->>'costo','')::bigint;
    if c is not null and c > 0 and es_admin() then
      insert into costos(producto_id, costo) values (p.id, c) on conflict (producto_id) do update set costo = excluded.costo;
    end if;
    perform _mov(p, 'repo', q, ref);
    v_items := v_items || jsonb_build_object('pid', p.id, 'sku', p.sku, 'nombre', p.nombre, 'cant', q,
                                         'descripcion', it->>'descripcion', 'costo', case when es_admin() then c end);
  end loop;
  update facturas set items = v_items where id = fid;
  return fid;
end $$;

revoke execute on all functions in schema public from anon, public;
grant execute on all functions in schema public to authenticated;

do $$ begin
  begin execute 'alter publication supabase_realtime add table public.facturas';
  exception when duplicate_object then null; end;
end $$;

-- ---------- Fotos de facturas (almacenamiento privado) ----------
insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('facturas', 'facturas', false, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

drop policy if exists facturas_ins on storage.objects;
create policy facturas_ins on storage.objects for insert to authenticated
  with check (bucket_id = 'facturas' and public.es_activo());
drop policy if exists facturas_sel on storage.objects;
create policy facturas_sel on storage.objects for select to authenticated
  using (bucket_id = 'facturas' and public.es_activo());
