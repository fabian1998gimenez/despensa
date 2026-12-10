-- Migración 05 · Permiso de lectura en el bucket de fotos de productos (necesario para reemplazar fotos)
drop policy if exists productos_sel on storage.objects;
create policy productos_sel on storage.objects for select to authenticated
  using (bucket_id = 'productos');
