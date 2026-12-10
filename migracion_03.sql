-- =====================================================================
-- Migración 03 · Fotos de productos, nombres corregidos, datos del ticket
-- =====================================================================

alter table public.productos add column if not exists foto text;

alter table public.config add column if not exists ruc text not null default '';
alter table public.config add column if not exists direccion text not null default '';
alter table public.config add column if not exists telefono text not null default '';
alter table public.config add column if not exists ticket_pie text not null default '¡Gracias por su compra!';

create or replace function public.guardar_config(d jsonb) returns void
language plpgsql security definer set search_path = public as
$$ begin
  perform _req_admin();
  update config set negocio = coalesce(nullif(trim(d->>'negocio'),''), negocio),
    limite_defecto = coalesce((d->>'limite_defecto')::bigint, limite_defecto),
    promo_mix_precio = coalesce((d->>'promo_mix_precio')::bigint, promo_mix_precio),
    ruc = coalesce(d->>'ruc', ruc), direccion = coalesce(d->>'direccion', direccion),
    telefono = coalesce(d->>'telefono', telefono), ticket_pie = coalesce(d->>'ticket_pie', ticket_pie)
  where id = 1;
end $$;

create or replace function public.set_foto_producto(pid uuid, url text) returns void
language plpgsql security definer set search_path = public as
$$ begin
  perform _req_admin();
  update productos set foto = nullif(trim(url),'') where id = pid;
end $$;

revoke execute on all functions in schema public from anon, public;
grant execute on all functions in schema public to authenticated;

-- Fotos de productos: lectura pública (solo imágenes de productos), escritura del administrador
insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('productos', 'productos', true, 3145728, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;
drop policy if exists productos_ins on storage.objects;
create policy productos_ins on storage.objects for insert to authenticated
  with check (bucket_id = 'productos' and public.es_admin());
drop policy if exists productos_upd on storage.objects;
create policy productos_upd on storage.objects for update to authenticated
  using (bucket_id = 'productos' and public.es_admin());
drop policy if exists productos_del on storage.objects;
create policy productos_del on storage.objects for delete to authenticated
  using (bucket_id = 'productos' and public.es_admin());

-- Nombres corregidos (solo si todavía tienen el nombre original de la carga inicial)
update public.productos p set nombre = v.nuevo
from (values
  ('HEL-CH','Helado vaso chico','Helado en vaso chico'),
  ('HEL-ME','Helado vaso mediano','Helado en vaso mediano'),
  ('HEL-GR','Helado vaso grande','Helado en vaso grande'),
  ('BOT-BRA','Brahmita','Brahmita botellita 340 ml'),
  ('BOT-PIL','Pilsen chica','Pilsen botellita 340 ml'),
  ('GR-BRA','Brahma grande','Brahma Chopp 940 ml'),
  ('GR-PIL','Pilsen grande','Pilsen 940 ml'),
  ('GR-BUD','Bud 66 grande','Bud 66 botella 710 ml'),
  ('GR-MUN','Munich Ultra grande','Munich Ultra 600 ml'),
  ('LAT-PIL-C','Pilsen lata corta','Pilsen lata 269 ml'),
  ('LAT-PIL-L','Pilsen lata larga','Pilsen lata 355 ml'),
  ('LAT-BRA-C','Brahma lata corta','Brahmita Chopp lata 269 ml'),
  ('LAT-SKO-C','Skol lata corta','Skol lata 269 ml'),
  ('LAT-MIC-C','Michelob Ultra lata corta','Michelob Ultra lata 269 ml'),
  ('LAT-BUD','Bud 66 lata','Bud 66 lata 269 ml'),
  ('LAT-BRU','Brahma Ultra lata','Brahmita Ultra lata 269 ml'),
  ('LAT-SUB','Sub Zero lata','Brahma Sub Zero lata 269 ml')
) as v(sku, viejo, nuevo)
where p.sku = v.sku and p.nombre = v.viejo;
