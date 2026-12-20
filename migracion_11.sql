-- Migración 11 · Venta por kilo (pan, salame, mortadela)
-- En los productos por kilo el stock y las cantidades se guardan en GRAMOS y el precio es por kg.
alter table public.productos add column if not exists por_kg boolean not null default false;

create or replace function public.guardar_producto(d jsonb) returns uuid
language plpgsql security definer set search_path = public as
$$ declare p productos; nuevo int; viejo int; pid uuid := nullif(d->>'id','')::uuid; begin
  perform _req_admin();
  nuevo := coalesce((d->>'stock')::int, 0);
  if pid is null then
    insert into productos(sku, nombre, categoria, precio, stock, minimo, promo_cant, promo_precio, promo_grupo, envase, extra, por_kg)
    values (upper(trim(d->>'sku')), trim(d->>'nombre'), coalesce(nullif(trim(d->>'categoria'),''),'General'),
            coalesce((d->>'precio')::bigint,0), nuevo, coalesce((d->>'minimo')::int,0),
            coalesce((d->>'promo_cant')::int,0), coalesce((d->>'promo_precio')::bigint,0),
            nullif(trim(coalesce(d->>'promo_grupo','')),''), coalesce(d->>'envase',''), coalesce((d->>'extra')::boolean,false), coalesce((d->>'por_kg')::boolean,false))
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
      por_kg = case when d ? 'por_kg' then coalesce((d->>'por_kg')::boolean,false) else por_kg end
    where id = pid returning * into p;
    if d ? 'stock' and nuevo <> viejo then perform _mov(p, 'ajuste', nuevo - viejo, 'Corrección manual'); end if;
  end if;
  insert into costos(producto_id, costo) values (p.id, coalesce((d->>'costo')::bigint,0))
  on conflict (producto_id) do update set costo = excluded.costo;
  return p.id;
end $$;

create or replace function public.registrar_venta(v jsonb) returns jsonb
language plpgsql security definer set search_path = public as
$$ declare
  cid uuid; it jsonb; p productos; q int; items jsonb := '[]'::jsonb;
  sub bigint := 0; promo_tot bigint := 0; costo_tot bigint := 0;
  n_ch int := 0; n_gr int := 0; t_ch int; t_gr int;
  gar bigint := 0; gnom text; tot bigint; rec bigint; met text := v->>'metodo';
  cli clientes; vid uuid; vnum bigint; saldo bigint; mix bigint;
  pool int := 0; pool_val bigint := 0; ptrios int; disc bigint := 0; comp date;
begin
  perform _req_activo();
  cid := _mi_caja();
  if met not in ('efectivo','transferencia','tarjeta','qr','credito','consumo') then raise exception 'Método de pago inválido'; end if;
  if jsonb_array_length(coalesce(v->'items','[]'::jsonb)) = 0 then raise exception 'El carrito está vacío'; end if;
  select promo_mix_precio into mix from config;
  if nullif(v->>'mix_precio','') is not null then mix := (v->>'mix_precio')::bigint; end if;

  for it in select * from jsonb_array_elements(v->'items') loop
    q := (it->>'qty')::int;
    if q is null or q < 1 then raise exception 'Cantidad inválida'; end if;
    select * into p from productos where id = (it->>'pid')::uuid and activo for update;
    if not found then raise exception 'Un producto del carrito ya no existe'; end if;
    if not p.extra and q > p.stock then raise exception 'Stock insuficiente de %: quedan %', p.nombre, case when p.por_kg then to_char(p.stock / 1000.0, 'FM999990D000') || ' kg' else p.stock::text end; end if;
    -- productos por kilo: la cantidad viene en gramos y el precio es por kg
    if p.por_kg then
      sub := sub + (round(q * p.precio / 100000.0) * 100)::bigint;  -- redondeado a la centena
      costo_tot := costo_tot + round(q * coalesce((select costo from costos where producto_id = p.id), 0) / 1000.0)::bigint;
    else
      sub := sub + q * p.precio;
      costo_tot := costo_tot + q * coalesce((select costo from costos where producto_id = p.id), 0);
    end if;
    -- promoción del mismo producto
    if not p.por_kg and p.promo_cant > 1 and p.promo_precio > 0 then
      disc := disc + greatest(0, (q / p.promo_cant) * (p.promo_cant * p.precio - p.promo_precio));
      if p.promo_grupo is not null then
        pool := pool + (q % p.promo_cant);
        pool_val := pool_val + (q % p.promo_cant) * p.precio;
      end if;
    end if;
    if p.envase = 'chica' then n_ch := n_ch + q; elsif p.envase = 'grande' then n_gr := n_gr + q; end if;
    items := items || jsonb_build_object('pid', p.id, 'sku', p.sku, 'nombre', p.nombre, 'qty', q, 'precio', p.precio, 'envase', p.envase, 'kg', p.por_kg);
  end loop;

  -- tríos mezclados del grupo de promoción (ej.: Brahmita + Pilsen chica)
  if pool >= 3 and mix > 0 then
    ptrios := pool / 3;
    disc := disc + greatest(0, ptrios * 3 * (pool_val / pool) - ptrios * mix);
  end if;

  -- envases y garantía
  t_ch := least(greatest(coalesce((v->>'trae_chica')::int, n_ch), 0), n_ch);
  t_gr := least(greatest(coalesce((v->>'trae_grande')::int, n_gr), 0), n_gr);
  if (n_ch - t_ch) + (n_gr - t_gr) > 0 then
    gar := greatest(coalesce((v->>'garantia')::bigint, 0), 0);
    gnom := nullif(trim(coalesce(v->>'garantia_nombre','')), '');
  end if;

  -- consumo familiar: si el cliente es de la familia, no se cobra nada
  if nullif(v->>'cliente_id','') is not null then
    select * into cli from clientes where id = (v->>'cliente_id')::uuid;
    if cli.familiar then met := 'consumo'; end if;
  end if;
  if met = 'consumo' then
    if cli.id is null or not cli.familiar then raise exception 'El consumo familiar solo se registra a nombre de un familiar'; end if;
    disc := sub; gar := 0; t_ch := 0; t_gr := 0; n_ch := 0; n_gr := 0;
  end if;

  tot := sub - disc + gar;

  if met = 'credito' then
    select * into cli from clientes where id = nullif(v->>'cliente_id','')::uuid and activo;
    if not found then raise exception 'Elegí el cliente para la venta a crédito'; end if;
    saldo := saldo_cliente(cli.id);
    if cli.limite > 0 and saldo + tot > cli.limite then
      raise exception 'Supera el límite de crédito de % (saldo %, límite %)', cli.nombre, saldo, cli.limite;
    end if;
    comp := nullif(v->>'compromiso','')::date;
  elsif nullif(v->>'cliente_id','') is not null then
    select * into cli from clientes where id = (v->>'cliente_id')::uuid;
  end if;
  if gar > 0 or (n_ch - t_ch) + (n_gr - t_gr) > 0 then
    gnom := coalesce(gnom, cli.nombre);
    if gnom is null then raise exception 'Indicá a nombre de quién queda la garantía de envases'; end if;
  end if;

  if met = 'efectivo' then
    rec := coalesce(nullif(v->>'recibido','')::bigint, tot);
    if rec < tot then raise exception 'El monto recibido es menor al total'; end if;
  end if;

  insert into ventas(usuario, usuario_nombre, caja_id, cliente_id, cliente_nombre, metodo, items, subtotal, descuento, garantia, total,
                     recibido, vuelto, compromiso, trae_chica, trae_grande)
  values (auth.uid(), mi_nombre(), cid, cli.id, coalesce(cli.nombre, 'Consumidor final'), met, items, sub, disc, gar, tot,
          rec, case when rec is null then null else rec - tot end, comp, t_ch, t_gr)
  returning id, numero into vid, vnum;
  insert into venta_costos(venta_id, costo) values (vid, costo_tot);

  for it in select * from jsonb_array_elements(items) loop
    if not coalesce((select extra from productos where id = (it->>'pid')::uuid), false) then
      update productos set stock = stock - (it->>'qty')::int where id = (it->>'pid')::uuid returning * into p;
      perform _mov(p, 'venta', -(it->>'qty')::int, 'Venta N° ' || vnum);
    end if;
  end loop;

  if met = 'credito' then
    insert into cuenta(cliente_id, tipo, monto, metodo, referencia, venta_id, compromiso, usuario, usuario_nombre, caja_id)
    values (cli.id, 'cargo', tot, 'credito', 'Venta N° ' || vnum, vid, comp, auth.uid(), mi_nombre(), cid);
    if comp is not null then update clientes set compromiso = comp where id = cli.id; end if;
  end if;

  if (n_ch - t_ch) + (n_gr - t_gr) > 0 then
    insert into garantias(venta_id, cliente_id, nombre, envases_chica, envases_grande, monto, metodo, usuario, usuario_nombre, caja_id)
    values (vid, cli.id, gnom, n_ch - t_ch, n_gr - t_gr, gar, met, auth.uid(), mi_nombre(), cid);
  end if;
  perform _env('chica', t_ch, 'Venta N° ' || vnum || ' (cliente trajo envases)');
  perform _env('grande', t_gr, 'Venta N° ' || vnum || ' (cliente trajo envases)');

  return jsonb_build_object('id', vid, 'numero', vnum, 'total', tot, 'descuento', disc, 'garantia', gar,
                            'vuelto', case when rec is null then null else rec - tot end);
end $$;

-- Mortadela: pasa a venderse por kilo (las 2 unidades de stock se toman como 2 kg)
update productos set por_kg = true, precio = 24000, stock = stock * 1000, minimo = 1000
where sku = 'COM-PRO-MOR' and not por_kg;
-- Pan y salame por kilo
insert into productos(sku, nombre, categoria, precio, stock, minimo, por_kg)
select x.sku, x.nombre, 'Comestibles', x.precio, 0, 1000, true
from (values ('PAN-KG','Pan (por kilo)',14000),('COM-SAL-KG','Salame (por kilo)',20000)) as x(sku,nombre,precio)
where not exists (select 1 from productos p where p.sku = x.sku);

revoke execute on all functions in schema public from anon, public;
grant execute on all functions in schema public to authenticated;
