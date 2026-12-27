-- Migración 13 · Productos en BORRADOR y margen de ganancia por defecto
-- Los productos nuevos que llegan en una factura se crean como borrador, con precio de venta
-- sugerido = costo + margen (por defecto 60 %), redondeado a la centena hacia arriba.
-- Guardar el producto desde Editar lo confirma (sale de borrador).
alter table public.config add column if not exists margen int not null default 60;
alter table public.productos add column if not exists borrador boolean not null default false;

create or replace function public.precio_sugerido(costo bigint) returns bigint
language sql stable security definer set search_path = public as
$$ select (ceil(greatest(coalesce(costo,0),0) * (100 + coalesce((select margen from config where id = 1), 60)) / 10000.0) * 100)::bigint $$;

create or replace function public.guardar_config(d jsonb) returns void
language plpgsql security definer set search_path = public as
$$ begin
  perform _req_admin();
  update config set negocio = coalesce(nullif(trim(d->>'negocio'),''), negocio),
    limite_defecto = coalesce((d->>'limite_defecto')::bigint, limite_defecto),
    promo_mix_precio = coalesce((d->>'promo_mix_precio')::bigint, promo_mix_precio),
    ruc = coalesce(d->>'ruc', ruc), direccion = coalesce(d->>'direccion', direccion),
    telefono = coalesce(d->>'telefono', telefono), ticket_pie = coalesce(d->>'ticket_pie', ticket_pie),
    margen = coalesce(least(greatest((d->>'margen')::int, 0), 500), margen)
  where id = 1;
end $$;

create or replace function public.guardar_producto(d jsonb) returns uuid
language plpgsql security definer set search_path = public as
$$ declare p productos; nuevo int; viejo int; pid uuid := nullif(d->>'id','')::uuid; begin
  perform _req_admin();
  nuevo := coalesce((d->>'stock')::int, 0);
  if pid is null then
    insert into productos(sku, nombre, categoria, precio, stock, minimo, promo_cant, promo_precio, promo_grupo, envase, extra, por_kg, borrador)
    values (upper(trim(d->>'sku')), trim(d->>'nombre'), coalesce(nullif(trim(d->>'categoria'),''),'General'),
            coalesce((d->>'precio')::bigint,0), nuevo, coalesce((d->>'minimo')::int,0),
            coalesce((d->>'promo_cant')::int,0), coalesce((d->>'promo_precio')::bigint,0),
            nullif(trim(coalesce(d->>'promo_grupo','')),''), coalesce(d->>'envase',''), coalesce((d->>'extra')::boolean,false), coalesce((d->>'por_kg')::boolean,false), coalesce((d->>'borrador')::boolean,false))
    returning * into p;
    if nuevo <> 0 then perform _mov(p, 'alta', nuevo, 'Nuevo producto'); end if;
  else
    select * into p from productos where id = pid for update;
    if not found then raise exception 'Producto no encontrado'; end if;
    viejo := p.stock;
    update productos set sku = upper(trim(d->>'sku')), nombre = trim(d->>'nombre'),
      categoria = coalesce(nullif(trim(d->>'categoria'),''),'General'), precio = coalesce((d->>'precio')::bigint,0),
      stock = case when d ? 'stock' then nuevo else stock end, minimo = coalesce((d->>'minimo')::int,0), promo_cant = coalesce((d->>'promo_cant')::int,0),
      promo_precio = coalesce((d->>'promo_precio')::bigint,0), promo_grupo = nullif(trim(coalesce(d->>'promo_grupo','')),''),
      envase = coalesce(d->>'envase',''),
      extra = case when d ? 'extra' then coalesce((d->>'extra')::boolean,false) else extra end,
      por_kg = case when d ? 'por_kg' then coalesce((d->>'por_kg')::boolean,false) else por_kg end,
      borrador = coalesce((d->>'borrador')::boolean, false)   -- guardar desde Editar confirma el producto
    where id = pid returning * into p;
    if d ? 'stock' and nuevo <> viejo then perform _mov(p, 'ajuste', nuevo - viejo, 'Corrección manual'); end if;
  end if;
  insert into costos(producto_id, costo) values (p.id, coalesce((d->>'costo')::bigint,0))
  on conflict (producto_id) do update set costo = excluded.costo;
  return p.id;
end $$;

create or replace function public.reponer_factura(d jsonb) returns uuid
language plpgsql security definer set search_path = public as
$$ declare fid uuid; it jsonb; p productos; q int; c bigint; ref text; v_items jsonb := '[]'::jsonb;
  nv jsonb; vsku text; base text; n int; pid uuid; nuevos int := 0; begin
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
    c := nullif(it->>'costo','')::bigint;
    pid := nullif(it->>'pid','')::uuid;
    -- producto nuevo desde la factura: queda en BORRADOR con precio sugerido (costo + margen)
    nv := it->'nuevo';
    if pid is null and nv is not null then
      perform _req_admin();
      if coalesce(trim(nv->>'nombre'),'') = '' then raise exception 'Falta el nombre de un producto nuevo'; end if;
      vsku := upper(regexp_replace(coalesce(nullif(trim(nv->>'sku'),''), 'NUEVO'), '[^A-Za-z0-9-]', '', 'g'));
      n := 2; base := vsku; while exists (select 1 from productos where upper(sku) = vsku) loop vsku := base || '-' || n; n := n + 1; end loop;
      insert into productos(sku, nombre, categoria, precio, stock, minimo, envase, borrador)
      values (vsku, trim(nv->>'nombre'), coalesce(nullif(trim(nv->>'categoria'),''), 'Sin categoría'),
              precio_sugerido(coalesce(c, 0)), 0, 6, coalesce(nv->>'envase',''), true)
      returning id into pid;
      nuevos := nuevos + 1;
    end if;
    update productos set stock = stock + q where id = pid and activo returning * into p;
    if not found then raise exception 'Producto no encontrado en la factura'; end if;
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
