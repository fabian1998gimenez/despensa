-- Migración 12 · Facturas en PDF: el depósito "facturas" acepta también PDF (hasta 10 MB).
-- La columna facturas.foto puede guardar varios archivos separados por "|".
update storage.buckets
set allowed_mime_types = array['image/jpeg','image/png','image/webp','application/pdf'],
    file_size_limit = 10485760
where id = 'facturas';
