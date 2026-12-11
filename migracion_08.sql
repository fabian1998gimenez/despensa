-- Migración 08 · Consumo familiar: lo que se llevan los clientes marcados como familia
-- descuenta stock pero no entra dinero (total 0); su costo cuenta como pérdida.
alter table public.clientes add column if not exists familiar boolean not null default false;

create or replace function public.guardar_cliente(d jsonb) returns uuid
language plpgsql security definer set search_path = public as
$$ declare cid uuid := nullif(d->>'id','')::uuid; lim bigint; begin
  perform _req_activo();
  if coalesce(trim(d->>'nombre'),'') = '' then raise exception 'Falta el nombre del cliente'; end if;
  if cid is null then
    lim := case when es_admin() and d ? 'limite' then coalesce((d->>'limite')::bigint,0) else (select limite_defecto from config) end;
    insert into clientes(nombre, doc, tel, limite, nota, creado_por, familiar)
    values (trim(d->>'nombre'), coalesce(d->>'doc',''), coalesce(d->>'tel',''), lim, coalesce(d->>'nota',''), mi_nombre(),
            es_admin() and coalesce((d->>'familiar')::boolean, false))
    returning id into cid;
  else
    perform _req_admin();
    update clientes set nombre = trim(d->>'nombre'), doc = coalesce(d->>'doc',''), tel = coalesce(d->>'tel',''),
      limite = coalesce((d->>'limite')::bigint,0), nota = coalesce(d->>'nota',''),
      compromiso = case when d ? 'compromiso' then nullif(d->>'compromiso','')::date else compromiso end,
      familiar = case when d ? 'familiar' then coalesce((d->>'familiar')::boolean, false) else familiar end
    where id = cid;
  end if;
  return cid;
end $$;

-- Los tres familiares: si ya existen como clientes se marcan, si no se crean.
update clientes set familiar = true where activo and translate(lower(trim(nombre)),'áéíóú','aeiou') in ('gladis gonzalez','jorge gimenez','fabian gimenez');
insert into clientes(nombre, nota, familiar, creado_por)
select x.n, 'Familia: consumo sin cobro', true, 'Sistema' from (values ('Gladis Gonzalez'),('Jorge Gimenez'),('Fabian Gimenez')) as x(n)
where not exists (select 1 from clientes c where c.activo and translate(lower(trim(c.nombre)),'áéíóú','aeiou') = lower(x.n));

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
    if q > p.stock then raise exception 'Stock insuficiente de %: quedan %', p.nombre, p.stock; end if;
    sub := sub + q * p.precio;
    costo_tot := costo_tot + q * coalesce((select costo from costos where producto_id = p.id), 0);
    -- promoción del mismo producto
    if p.promo_cant > 1 and p.promo_precio > 0 then
      disc := disc + greatest(0, (q / p.promo_cant) * (p.promo_cant * p.precio - p.promo_precio));
      if p.promo_grupo is not null then
        pool := pool + (q % p.promo_cant);
        pool_val := pool_val + (q % p.promo_cant) * p.precio;
      end if;
    end if;
    if p.envase = 'chica' then n_ch := n_ch + q; elsif p.envase = 'grande' then n_gr := n_gr + q; end if;
    items := items || jsonb_build_object('pid', p.id, 'sku', p.sku, 'nombre', p.nombre, 'qty', q, 'precio', p.precio, 'envase', p.envase);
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
    update productos set stock = stock - (it->>'qty')::int where id = (it->>'pid')::uuid returning * into p;
    perform _mov(p, 'venta', -(it->>'qty')::int, 'Venta N° ' || vnum);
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


revoke execute on all functions in schema public from anon, public;
grant execute on all functions in schema public to authenticated;
